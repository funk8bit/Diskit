import DiskitProductCore
import DiskitLocalization
import Foundation
import Glibc
import CDiskitLinux
import DiskitScanner
import Synchronization

/// Captured after resolving an exact retained-scan identity, never from a UI
/// display path. Nanosecond timestamps protect a confirmed replacement target.
public struct LinuxMutationIdentity: Sendable, Equatable {
    let device: UInt64
    let inode: UInt64
    let mode: UInt32
    let size: Int64
    let mtime: Int64
    let mtimeNS: Int64
    let ctime: Int64
    let ctimeNS: Int64
    public var isDirectory: Bool { mode & UInt32(S_IFMT) == UInt32(S_IFDIR) }
    fileprivate init(_ value: stat) {
        device = UInt64(value.st_dev); inode = UInt64(value.st_ino)
        mode = value.st_mode; size = Int64(value.st_size)
        mtime = Int64(value.st_mtim.tv_sec); mtimeNS = Int64(value.st_mtim.tv_nsec)
        ctime = Int64(value.st_ctim.tv_sec); ctimeNS = Int64(value.st_ctim.tv_nsec)
    }
    public static func capture(_ path: String) throws -> Self {
        var value = stat()
        guard lstat(path, &value) == 0 else { throw failure(.operation_inspect_item) }
        let kind = value.st_mode & UInt32(S_IFMT)
        guard kind == UInt32(S_IFREG) || kind == UInt32(S_IFDIR) else {
            throw GatheredActionError(ProductMessage(.operation_unsupported_kind))
        }
        return Self(value)
    }
    public func revalidate(_ path: String, contents: Bool = true) throws {
        let current = try Self.capture(path)
        guard contents ? current == self :
                current.device == device && current.inode == inode && current.mode == mode else {
            throw GatheredActionError(ProductMessage(.operation_changed))
        }
    }
}

private func failure(_ operation: ProductMessageKey) -> GatheredActionError {
    GatheredActionError(ProductMessage(operation, arguments: ["detail": String(cString: strerror(errno))]))
}

/// `error` as people read it: a Gather failure's own message, Cancelled, or
/// `ProductMessage(error:)`; never its Swift description alone.
private func message(for error: Error) -> ProductMessage {
    if let error = error as? GatheredActionError, let message = error.localizedMessage { return message }
    return error is CancellationError ? ProductMessage(.operation_cancelled) : ProductMessage(error: error)
}

/// `messages` as one detail, joined with `list.join-sentence`; nil when empty.
private func joined(_ messages: [ProductMessage]) -> ProductMessage? {
    guard let first = messages.first else { return nil }
    return messages.dropFirst().reduce(first) { ProductMessage(.list_join_sentence, messages: ["first": $0, "second": $1]) }
}

/// Where an item stays at a private location, and why.
private func keptItem(_ path: String, _ detail: ProductMessage) -> ProductMessage {
    ProductMessage(.operation_kept_item, arguments: ["path": path], messages: ["detail": detail])
}

/// The system's text for the current errno, already in the user's language.
private func systemText() -> ProductMessage {
    ProductMessage(.error_system_text, arguments: ["detail": String(cString: strerror(errno))])
}

/// Every entry beneath a folder as lstat sees it, keyed by its path bytes
/// below the folder. A folder Move through a staged copy compares it before
/// commit and again before removing the source, so a change anywhere in the
/// tree during the copy is never lost with the source.
struct LinuxTreeManifest: Equatable {
    private(set) var entries: [[UInt8]: LinuxMutationIdentity] = [:]

    static func capture(_ path: String) throws -> Self {
        let descriptor = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw failure(.operation_inspect_item) }
        var manifest = Self()
        try manifest.add(directory: descriptor, prefix: [])
        return manifest
    }

    func revalidate(_ path: String) throws {
        guard try Self.capture(path) == self else { throw GatheredActionError(ProductMessage(.operation_changed)) }
    }

    /// Removes the folder at `path` entry by entry, each checked through the
    /// open folder above it just before removal, and only entries recorded
    /// here unchanged: a folder by identity, since its contents are checked
    /// in turn, and anything else also by size and modification time (not
    /// ctime, which removing another link changes). Anything else, such as an
    /// entry added after the last comparison, stays with the folders above
    /// it, and the result is false.
    func remove(_ path: String) throws -> Bool {
        let descriptor = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw failure(.operation_delete_failed) }
        guard try remove(directory: descriptor, prefix: []) else { return false }
        if rmdir(path) == 0 { return true }
        guard errno == ENOTEMPTY || errno == EEXIST else { throw failure(.operation_delete_failed) }
        return false
    }

    /// Removes what it may inside the folder open as `descriptor`, which it
    /// consumes, and reports whether that was everything.
    private func remove(directory descriptor: Int32, prefix: [UInt8]) throws -> Bool {
        guard let stream = fdopendir(descriptor) else {
            let error = failure(.operation_delete_failed)
            close(descriptor)
            throw error
        }
        defer { closedir(stream) }
        let directory = dirfd(stream)
        // Every name is read first: removing entries during a listing leaves
        // the rest of it unspecified.
        var names: [[UInt8]] = []
        while true {
            errno = 0
            guard let entry = readdir(stream) else {
                guard errno == 0 else { throw failure(.operation_delete_failed) }
                break
            }
            guard let length = LinuxMetadataAdapter.rawNameLength(entry) else { throw failure(.operation_delete_failed) }
            if !LinuxMetadataAdapter.isDotName(entry, length: length) {
                names.append(LinuxMetadataAdapter.rawName(entry, length: length))
            }
        }
        var complete = true
        for name in names {
            try Task.checkCancellation()
            let path = prefix.isEmpty ? name : prefix + [47] + name
            // The name, NUL-terminated on the stack, lasts through the
            // removal of what a folder holds and then of the folder.
            let removed = try LinuxMetadataAdapter.withNullTerminatedName(name) { named -> Bool in
                var value = stat()
                guard fstatat(directory, named, &value, AT_SYMLINK_NOFOLLOW) == 0 else {
                    throw failure(.operation_delete_failed)
                }
                let current = LinuxMutationIdentity(value)
                guard let recorded = entries[path], recorded.device == current.device, recorded.inode == current.inode,
                      recorded.mode == current.mode, current.isDirectory || (recorded.size == current.size
                        && recorded.mtime == current.mtime && recorded.mtimeNS == current.mtimeNS) else {
                    return false
                }
                if current.isDirectory {
                    let child = openat(directory, named, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                    guard child >= 0 else { throw failure(.operation_delete_failed) }
                    guard try remove(directory: child, prefix: path) else { return false }
                }
                if unlinkat(directory, named, current.isDirectory ? AT_REMOVEDIR : 0) != 0 {
                    guard current.isDirectory, errno == ENOTEMPTY || errno == EEXIST else {
                        throw failure(.operation_delete_failed)
                    }
                    return false
                }
                return true
            }
            if !removed { complete = false }
        }
        return complete
    }

    /// Adds the folder open as `descriptor`, which it consumes, and every
    /// folder inside it, without following links.
    private mutating func add(directory descriptor: Int32, prefix: [UInt8]) throws {
        guard let stream = fdopendir(descriptor) else {
            let error = failure(.operation_inspect_item)
            close(descriptor)
            throw error
        }
        defer { closedir(stream) }
        try Task.checkCancellation()
        let directory = dirfd(stream)
        while true {
            errno = 0
            guard let entry = readdir(stream) else {
                guard errno == 0 else { throw failure(.operation_inspect_item) }
                return
            }
            guard let length = LinuxMetadataAdapter.rawNameLength(entry) else { throw failure(.operation_inspect_item) }
            if LinuxMetadataAdapter.isDotName(entry, length: length) { continue }
            let name = LinuxMetadataAdapter.rawName(entry, length: length)
            // The name in place: this stream is not read again until the
            // calls that take it are done.
            let named = LinuxMetadataAdapter.namePointer(entry)
            var value = stat()
            guard fstatat(directory, named, &value, AT_SYMLINK_NOFOLLOW) == 0 else {
                throw failure(.operation_inspect_item)
            }
            let path = prefix.isEmpty ? name : prefix + [47] + name
            entries[path] = LinuxMutationIdentity(value)
            guard value.st_mode & UInt32(S_IFMT) == UInt32(S_IFDIR) else { continue }
            let child = openat(directory, named, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard child >= 0 else { throw failure(.operation_inspect_item) }
            try add(directory: child, prefix: path)
        }
    }
}

/// Refuses every remaining item of a FileManager copy or removal once the
/// task is cancelled or `boundary` throws, so that the call ends without
/// acting on the rest. `failure` then holds the reason. It serves one
/// synchronous call on one thread, which the delegate protocol's Sendable
/// requirement cannot see.
private final class Interruption: NSObject, FileManagerDelegate, @unchecked Sendable {
    private let boundary: LinuxGatheredActions.Boundary
    private(set) var failure: Error?
    init(_ boundary: @escaping LinuxGatheredActions.Boundary) { self.boundary = boundary }

    private func proceed(_ path: String) -> Bool {
        guard failure == nil else { return false }
        do { try Task.checkCancellation(); try boundary(path) } catch { failure = error }
        return failure == nil
    }
    func fileManager(_ fileManager: FileManager, shouldCopyItemAtPath srcPath: String, toPath dstPath: String) -> Bool { proceed(dstPath) }
    func fileManager(_ fileManager: FileManager, shouldCopyItemAt srcURL: URL, to dstURL: URL) -> Bool { proceed(dstURL.path) }
    func fileManager(_ fileManager: FileManager, shouldRemoveItemAtPath path: String) -> Bool { proceed(path) }
    func fileManager(_ fileManager: FileManager, shouldRemoveItemAt url: URL) -> Bool { proceed(url.path) }
    // The protocol has no default implementations on Linux. The rest state
    // FileManager's own behaviour: an item proceeds, and an error ends the call.
    func fileManager(_ fileManager: FileManager, shouldMoveItemAtPath srcPath: String, toPath dstPath: String) -> Bool { true }
    func fileManager(_ fileManager: FileManager, shouldMoveItemAt srcURL: URL, to dstURL: URL) -> Bool { true }
    func fileManager(_ fileManager: FileManager, shouldLinkItemAtPath srcPath: String, toPath dstPath: String) -> Bool { true }
    func fileManager(_ fileManager: FileManager, shouldLinkItemAt srcURL: URL, to dstURL: URL) -> Bool { true }
    func fileManager(_ fileManager: FileManager, shouldProceedAfterError error: Error, copyingItemAtPath srcPath: String, toPath dstPath: String) -> Bool { false }
    func fileManager(_ fileManager: FileManager, shouldProceedAfterError error: Error, copyingItemAt srcURL: URL, to dstURL: URL) -> Bool { false }
    func fileManager(_ fileManager: FileManager, shouldProceedAfterError error: Error, movingItemAtPath srcPath: String, toPath dstPath: String) -> Bool { false }
    func fileManager(_ fileManager: FileManager, shouldProceedAfterError error: Error, movingItemAt srcURL: URL, to dstURL: URL) -> Bool { false }
    func fileManager(_ fileManager: FileManager, shouldProceedAfterError error: Error, linkingItemAtPath srcPath: String, toPath dstPath: String) -> Bool { false }
    func fileManager(_ fileManager: FileManager, shouldProceedAfterError error: Error, linkingItemAt srcURL: URL, to dstURL: URL) -> Bool { false }
    func fileManager(_ fileManager: FileManager, shouldProceedAfterError error: Error, removingItemAtPath path: String) -> Bool { false }
    func fileManager(_ fileManager: FileManager, shouldProceedAfterError error: Error, removingItemAt url: URL) -> Bool { false }
}

/// A Trash child while it runs: what it has written to standard error, and
/// the kill a cancellation sends, once and only until the child is reaped.
private final class TrashChild: @unchecked Sendable {
    private let lock = NSLock()
    private var process: pid_t = 0
    private var cancelled = false, killed = false
    private var written = Data()

    var diagnostics: String { lock.withLock { String(decoding: written, as: UTF8.self) } }

    /// Runs `launch`, which returns the child's process ID. A cancellation
    /// that came first kills the child at once.
    func start(_ launch: () throws -> pid_t) throws {
        try lock.withLock { process = try launch(); if cancelled { kill() } }
    }
    func cancel() { lock.withLock { cancelled = true; kill() } }
    /// Called once the child is reaped. Returns whether it was killed.
    func exited() -> Bool { lock.withLock { process = 0; return killed } }
    private func kill() {
        if process != 0, !killed { killed = Glibc.kill(process, SIGKILL) == 0 }
    }
    /// Takes what `descriptor`, which must not block, has to read now.
    /// Returns false once it can give no more.
    func drain(_ descriptor: Int32) -> Bool {
        lock.withLock {
            var buffer = [UInt8](repeating: 0, count: 4096)
            while true {
                let count = read(descriptor, &buffer, buffer.count)
                if count > 0 { written.append(contentsOf: buffer[..<count]) }
                else if count == 0 || errno != EINTR { return count < 0 && errno == EAGAIN }
            }
        }
    }
}

public enum LinuxGatheredActions {
    public typealias Decide = @Sendable (_ kind: GatheredPromptKind, _ name: String, _ directory: Bool,
                                          _ replacementAllowed: Bool) async throws -> GatheredDecision

    public static func path(for target: InspectionTarget, root: String) throws -> String {
        guard !target.relativePathComponents.isEmpty else {
            throw GatheredActionError(ProductMessage(.operation_scan_root))
        }
        let components = try target.relativePathComponents.map { bytes -> String in
            guard let name = String(bytes: bytes, encoding: .utf8), !name.isEmpty,
                  name != ".", name != "..", !bytes.contains(0), !bytes.contains(47) else {
                throw GatheredActionError(ProductMessage(.operation_invalid_name))
            }
            return name
        }
        return URL(fileURLWithPath: root).appendingPathComponent(components.joined(separator: "/")).path
    }

    /// Captures the mutation identity at `path` only if it is the object the
    /// scan recorded for `target`, compared as the scanner records it (mount
    /// scope and inode). Revalidating `target` alone checks its own scan root,
    /// so it cannot detect a path built under a different root.
    public static func captureScannedIdentity(_ path: String, of target: InspectionTarget) throws -> LinuxMutationIdentity {
        let identity = try LinuxMutationIdentity.capture(path)
        let scanned = try path.withCString {
            try LinuxMetadataAdapter().fileMetadata(directoryDescriptor: AT_FDCWD, name: $0, noFollow: true)
        }
        let expected = target.inspectionIdentity
        guard identity.inode == expected.low, scanned.identity.inode == expected.low,
              scanned.identity.scope.low == expected.high else {
            throw GatheredActionError(ProductMessage(.operation_changed))
        }
        return identity
    }

    /// The renames that claim and commit a Move, replacing or refusing an
    /// existing name. Tests substitute one that fails as some filesystems do.
    typealias Rename = @Sendable (_ from: String, _ to: String, _ replace: Bool) -> Int32

    static let systemRename: Rename = { from, to, replace in
        from.withCString { source in to.withCString { destination in
            replace ? Glibc.rename(source, destination) : du_linux_rename_no_replace(source, destination)
        } }
    }

    /// The hard link of the no-replace fallback. Tests substitute one that
    /// fails as filesystems without hard links do, or that lets another item
    /// replace the link.
    typealias Link = @Sendable (_ from: String, _ to: String) -> Int32

    static let systemLink: Link = { from, to in Glibc.link(from, to) }

    /// Runs between the last check of a step and the call that acts on
    /// `path`. Tests substitute one that swaps another item in there.
    typealias Boundary = @Sendable (_ path: String) throws -> Void

    /// The Trash command, which takes the item's path as its last argument.
    /// GIO is the desktop-native Trash implementation. Tests substitute a
    /// child that stalls or fails.
    static let systemTrash = ["/usr/bin/gio", "trash", "--"]

    public static func perform(action: GatheredAction, source: String,
        identity: LinuxMutationIdentity, destination: String?,
        revalidate: @Sendable () async throws -> Void, decide: Decide
    ) async throws {
        try await perform(action: action, source: source, identity: identity, destination: destination,
                          revalidate: revalidate, decide: decide, rename: systemRename)
    }

    static func perform(action: GatheredAction, source: String,
        identity: LinuxMutationIdentity, destination: String?,
        revalidate: @Sendable () async throws -> Void, decide: Decide, rename: Rename,
        boundary: Boundary = { _ in }, trash: [String] = systemTrash, link: Link = systemLink
    ) async throws {
        try Task.checkCancellation()
        try await revalidate()
        try Task.checkCancellation()
        try identity.revalidate(source)
        switch action {
        case .delete:
            let choice = try await decide(.delete, URL(fileURLWithPath: source).lastPathComponent,
                                          identity.isDirectory, false)
            if choice == .cancel { throw CancellationError() }
            guard choice == .delete else { throw GatheredActionError(ProductMessage(.operation_skipped), skipped: true) }
            try Task.checkCancellation()
            try await revalidate()
            try Task.checkCancellation()
            try identity.revalidate(source)
            try boundary(source)
            var kept: [ProductMessage] = []
            do {
                guard let claimed = try claim(source, identity: identity, kept: &kept) else {
                    throw failure(.operation_delete_failed)
                }
                do {
                    try interruptibly(boundary) {
                        try $0.removeItem(atPath: claimed)
                    }
                }
                catch {
                    // Whatever is left goes back where it was.
                    if let left = restore(claimed, to: source) { kept.append(left) }
                    guard error is CancellationError else {
                        throw GatheredActionError(ProductMessage(.operation_delete_failed, messages: ["detail": message(for: error)]), partial: identity.isDirectory)
                    }
                    // A cancelled Delete leaves a file whole. A folder may
                    // already have lost entries.
                    guard identity.isDirectory else { throw error }
                    throw GatheredActionError(ProductMessage(.operation_delete_failed,
                        messages: ["detail": ProductMessage(.operation_cancelled)]), partial: true)
                }
            } catch { throw keeping(kept, error) }
        case .trash:
            try Task.checkCancellation()
            try await revalidate()
            try Task.checkCancellation()
            // No shell, force, permanent-delete fallback, or synthetic Trash
            // directory is used.
            guard FileManager.default.isExecutableFile(atPath: trash[0]) else {
                throw GatheredActionError(ProductMessage(.operation_trash_unavailable))
            }
            let process = Process()
            process.executableURL = URL(fileURLWithPath: trash[0])
            process.arguments = trash.dropFirst() + [source]
            process.standardOutput = FileHandle.nullDevice
            try boundary(source)
            // simplified: gio trashes a pathname, so Trash alone checks after
            // `boundary`, as late as it can. An item that takes the source
            // path while gio starts and resolves it is still trashed instead
            // (recoverably). Upgrade path: a bound freedesktop.org Trash
            // implementation that claims the checked object, as Delete does,
            // and records its original location in the .trashinfo itself.
            try identity.revalidate(source)
            let child = try await finish(process)
            // A child killed part-way may or may not have trashed the item.
            guard !child.interrupted else {
                throw GatheredActionError(ProductMessage(.operation_failed,
                    messages: ["detail": ProductMessage(.operation_cancelled)]), partial: true)
            }
            guard child.status == 0 else {
                throw GatheredActionError(ProductMessage(.operation_trash_failed, arguments: ["detail": child.diagnostics]))
            }
        case .move:
            guard let destination else { throw GatheredActionError(ProductMessage(.operation_choose_destination)) }
            try await move(source: source, identity: identity, folder: destination,
                           revalidate: revalidate, decide: decide, rename: rename, boundary: boundary, link: link)
        }
    }

    /// Runs the Trash child and waits for it without holding a thread.
    /// Cancelling the task kills the child, and it has been reaped when this
    /// returns. Standard error is taken as it arrives and never read to its
    /// end, which a descendant of the child could keep open.
    private static func finish(_ process: Process) async throws
        -> (status: Int32, interrupted: Bool, diagnostics: String) {
        let child = TrashChild()
        let errors = Pipe()
        process.standardError = errors
        let reading = errors.fileHandleForReading
        let descriptor = reading.fileDescriptor
        // simplified: Foundation's Pipe makes both ends without close-on-exec,
        // so they get it here; a child another thread starts in between
        // inherits them. Upgrade path: pipe2 through the C shim. The Trash
        // child still gets its standard error: a duplicate lacks the flag.
        guard fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL) | O_NONBLOCK) == 0,
              fcntl(descriptor, F_SETFD, FD_CLOEXEC) == 0,
              fcntl(errors.fileHandleForWriting.fileDescriptor, F_SETFD, FD_CLOEXEC) == 0 else {
            throw failure(.operation_trash_failed)
        }
        reading.readabilityHandler = { if !child.drain($0.fileDescriptor) { $0.readabilityHandler = nil } }
        defer { reading.readabilityHandler = nil }
        let (status, interrupted): (Int32, Bool) = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                process.terminationHandler = { exited in
                    let killed = child.exited()
                    continuation.resume(returning: (exited.terminationStatus,
                                                    killed && exited.terminationReason == .uncaughtSignal))
                }
                do { try child.start { try process.run(); return process.processIdentifier } }
                catch { continuation.resume(throwing: error) }
            }
        } onCancel: { child.cancel() }
        _ = child.drain(descriptor)
        return (status, interrupted, child.diagnostics)
    }

    /// Runs a FileManager copy or removal that stops between items once the
    /// task is cancelled, throwing the cancellation. `boundary` runs before
    /// each item, with the path the call is about to create or remove.
    /// simplified: one file's data is copied to its end before the next
    /// check, however large the file. Upgrade path: a copy loop here that
    /// checks between chunks.
    private static func interruptibly(_ boundary: Boundary, _ body: (FileManager) throws -> Void) throws {
        try withoutActuallyEscaping(boundary) { boundary in
            let interruption = Interruption(boundary)
            let manager = FileManager()
            manager.delegate = interruption
            let result = Result { try body(manager) }
            if let failure = interruption.failure { throw failure }
            try result.get()
        }
    }

    /// The first free copy name beside `destination`. Stops at a name that
    /// cannot be inspected, such as one too long, and after 10,000 names.
    public static func keepBothDestination(_ destination: String, directory: Bool) throws -> String {
        let url = URL(fileURLWithPath: destination)
        let ext = directory ? "" : url.pathExtension
        let base = ext.isEmpty ? url.lastPathComponent : url.deletingPathExtension().lastPathComponent
        for number in 1 ... 10_000 {
            try Task.checkCancellation()
            let names = copyNames.withLock { $0 }
            let suffix = number == 1 ? names.suffix : names.number.replacingOccurrences(of: "{number}", with: String(number))
            let name = base + suffix + (ext.isEmpty ? "" : "." + ext)
            let path = url.deletingLastPathComponent().appendingPathComponent(name).path
            var value = stat()
            if lstat(path, &value) != 0 {
                guard errno == ENOENT else { throw failure(.operation_inspect_destination) }
                return path
            }
        }
        errno = EEXIST
        throw failure(.operation_inspect_destination)
    }

    /// The `operation.copy-suffix` and `operation.copy-number` text in the UI
    /// language, which the frontend sets; English until it does.
    public static let copyNames = Mutex((suffix: ProductMessageKey.operation_copy_suffix.english,
                                         number: ProductMessageKey.operation_copy_number.english))

    /// Renames without replacing anything at `to`. NFS, 9p and many FUSE
    /// filesystems reject renameat2's no-replace flag with EINVAL. There a
    /// file is linked and then unlinked, which also refuses an existing name.
    /// If that unlink fails, the link is removed again only while `to` is
    /// still the source's device and inode; an item that replaced it stays,
    /// and `kept` gains where and why, which makes the outcome partial.
    /// A folder, or a file where links are unsupported, fails with
    /// EOPNOTSUPP: a replacing rename would overwrite an item that appears
    /// after any absence check.
    /// simplified: such filesystems cannot take a folder Move, or a file Move
    /// without hard links. Upgrade path: a protocol with the same no-clobber
    /// guarantee, such as creating the folder with mkdir and moving each entry
    /// into it this way.
    static func renameNoReplace(_ from: String, _ to: String, directory: Bool, rename: Rename,
                                link: Link = systemLink, kept: inout [ProductMessage]) -> Int32 {
        if rename(from, to, false) == 0 { return 0 }
        guard errno == EINVAL else { return -1 }
        if !directory {
            var source = stat()
            guard lstat(from, &source) == 0 else { return -1 }
            if link(from, to) == 0 {
                if unlink(from) == 0 { return 0 }
                let code = errno
                // simplified: unlink takes a path, so an item that replaces
                // the link between this lstat and the unlink is still
                // removed; the window is those two calls. Upgrade path: claim
                // `to` under a private name first, as claim does, and unlink
                // only that, at the cost of moving an intruder away briefly.
                var linked = stat()
                if lstat(to, &linked) == 0, linked.st_dev == source.st_dev, linked.st_ino == source.st_ino {
                    if unlink(to) != 0 { kept.append(keptItem(to, systemText())) }
                } else {
                    kept.append(keptItem(to, ProductMessage(.operation_changed)))
                }
                errno = code
                return -1
            }
            guard errno == EPERM || errno == EOPNOTSUPP || errno == EMLINK else { return -1 }
        }
        errno = EOPNOTSUPP
        return -1
    }

    /// Renames the item at `path` to a new hidden name in `folder`, by
    /// default its own, so that the step that follows acts on the object that
    /// was checked rather than on whatever `path` names by then. Returns that
    /// name once it holds the object `identity` recorded. Any other item is
    /// put back, adding where it stays to `kept` if that fails, and the check
    /// throws. Returns nil, with `errno` set, when the rename fails.
    /// A Move claims `exclusive`ly: without RENAME_NOREPLACE (EINVAL), its
    /// later no-replace renames can place a file only through a hard link and
    /// never a folder (renameNoReplace), so that is established before the
    /// claim and the item can always be put back.
    private static func claim(_ path: String, identity: LinuxMutationIdentity, into folder: String? = nil,
                              rename: Rename = systemRename, exclusive: Bool = false,
                              kept: inout [ProductMessage]) throws -> String? {
        let parent = folder.map { URL(fileURLWithPath: $0) } ?? URL(fileURLWithPath: path).deletingLastPathComponent()
        let claimed = parent.appendingPathComponent(".diskit-claim-" + UUID().uuidString).path
        if rename(path, claimed, !exclusive) != 0 {
            guard exclusive, errno == EINVAL else { return nil }
            guard !identity.isDirectory else { errno = EOPNOTSUPP; return nil }
            guard link(path, claimed) == 0 else {
                if errno == EPERM || errno == EMLINK { errno = EOPNOTSUPP }
                return nil
            }
            guard unlink(claimed) == 0, rename(path, claimed, true) == 0 else { return nil }
        }
        do { try identity.revalidate(claimed, contents: false) }
        catch {
            if let left = restore(claimed, to: path, rename: rename) { kept.append(left) }
            throw error
        }
        return claimed
    }

    /// Puts a claimed item back at `path` without replacing anything there.
    /// Returns nil, or where the item stays and why, with any item that
    /// replaced its link at `path` (renameNoReplace).
    private static func restore(_ claimed: String, to path: String, rename: Rename = systemRename) -> ProductMessage? {
        var value = stat()
        let directory = lstat(claimed, &value) == 0 && value.st_mode & UInt32(S_IFMT) == UInt32(S_IFDIR)
        var left: [ProductMessage] = []
        guard renameNoReplace(claimed, path, directory: directory, rename: rename, kept: &left) != 0 else { return nil }
        return joined([keptItem(claimed, systemText())] + left)
    }

    /// `error`, or while items stay at the private locations in `kept`, a
    /// partial outcome that keeps its message and names those locations.
    private static func keeping(_ kept: [ProductMessage], _ error: Error) -> Error {
        guard !kept.isEmpty, let detail = joined([message(for: error)] + kept) else { return error }
        return GatheredActionError(ProductMessage(.operation_failed, messages: ["detail": detail]), partial: true)
    }

    /// A committed Move's outcome: success, or partial when `error` stopped
    /// the source's removal or items stay at the private locations in `kept`.
    private static func committed(after error: Error?, kept: [ProductMessage]) throws {
        guard let detail = joined((error.map { [message(for: $0)] } ?? []) + kept) else { return }
        throw GatheredActionError(ProductMessage(.operation_partial_move, messages: ["detail": detail]), partial: true)
    }

    /// Removes a committed Move's source only while it is the object that
    /// was copied. A folder is compared with its manifest once claimed and
    /// removed only as far as the manifest records it; what remains goes back.
    private static func removeSource(_ source: String, identity: LinuxMutationIdentity,
                                     manifest: LinuxTreeManifest?, kept: inout [ProductMessage]) throws {
        guard let claimed = try claim(source, identity: identity, kept: &kept) else {
            throw failure(.operation_delete_failed)
        }
        do {
            if let manifest {
                try manifest.revalidate(claimed)
                guard try manifest.remove(claimed) else { throw GatheredActionError(ProductMessage(.operation_changed)) }
            } else if unlink(claimed) != 0 {
                throw failure(.operation_delete_failed)
            }
        } catch {
            if let left = restore(claimed, to: source) { kept.append(left) }
            throw error
        }
    }

    private static func move(source: String, identity: LinuxMutationIdentity,
        folder: String, revalidate: @Sendable () async throws -> Void, decide: Decide, rename: Rename,
        boundary: Boundary, link: Link
    ) async throws {
        // Resolve chooser-selected aliases once, capture that directory, and
        // compare it again after prompts and staging. Never follow a collision.
        let folder = URL(fileURLWithPath: folder).resolvingSymlinksInPath().path
        let directoryIdentity = try LinuxMutationIdentity.capture(folder)
        guard directoryIdentity.isDirectory else { throw GatheredActionError(ProductMessage(.operation_destination_not_folder)) }
        let sourceURL = URL(fileURLWithPath: source)
        let canonicalSource = sourceURL.resolvingSymlinksInPath().path
        guard !identity.isDirectory || (folder != canonicalSource && !folder.hasPrefix(canonicalSource + "/")) else {
            throw GatheredActionError(ProductMessage(.operation_descendant))
        }
        var destination = URL(fileURLWithPath: folder).appendingPathComponent(sourceURL.lastPathComponent).path
        guard destination != source else { throw GatheredActionError(ProductMessage(.operation_same_folder), skipped: true) }
        var replacement: LinuxMutationIdentity?
        var existing = stat()
        if lstat(destination, &existing) == 0 {
            let captured = try? LinuxMutationIdentity.capture(destination)
            if let captured, captured.device == identity.device && captured.inode == identity.inode {
                throw GatheredActionError(ProductMessage(.operation_same_identity), skipped: true)
            }
            let allowed = !identity.isDirectory && captured != nil && captured?.isDirectory == false
            let choice = try await decide(.collision, sourceURL.lastPathComponent, identity.isDirectory, allowed)
            switch choice {
            case .cancel: throw CancellationError()
            case .skip: throw GatheredActionError(ProductMessage(.operation_skipped), skipped: true)
            case .keepBoth: destination = try keepBothDestination(destination, directory: identity.isDirectory)
            case .replace:
                guard allowed, let captured else { throw GatheredActionError(ProductMessage(.operation_replace_unavailable)) }
                replacement = captured
            case .delete: throw GatheredActionError(ProductMessage(.operation_invalid_decision))
            }
        } else if errno != ENOENT { throw failure(.operation_inspect_destination) }

        try Task.checkCancellation()
        try await revalidate()
        try Task.checkCancellation()
        try identity.revalidate(source)
        try directoryIdentity.revalidate(folder, contents: false)
        try replacement?.revalidate(destination)
        // Items this Move claimed or staged that stay at private locations.
        var kept: [ProductMessage] = []
        /// Renames `item` to the destination without replacing anything. A
        /// confirmed replacement is claimed first, put back if the commit
        /// fails, and otherwise removed; it is never renamed over.
        func commit(_ item: String, failing operation: ProductMessageKey) throws {
            var replaced: String?
            if let replacement {
                try boundary(destination)
                replaced = try claim(destination, identity: replacement, rename: rename, exclusive: true, kept: &kept)
                guard replaced != nil else { throw failure(operation) }
            }
            guard renameNoReplace(item, destination, directory: identity.isDirectory, rename: rename, link: link,
                                  kept: &kept) == 0 else {
                let error = failure(operation)
                if let replaced, let left = restore(replaced, to: destination, rename: rename) { kept.append(left) }
                throw error
            }
            if let replaced, unlink(replaced) != 0 { kept.append(keptItem(replaced, systemText())) }
        }
        if identity.device == directoryIdentity.device {
            // The claim is the rename into the destination folder; the commit
            // then stays within that folder.
            try boundary(source)
            let claimed: String?
            do { claimed = try claim(source, identity: identity, into: folder, rename: rename, exclusive: true, kept: &kept) }
            catch { throw keeping(kept, error) }
            if let claimed {
                do { try commit(claimed, failing: .operation_move_item) }
                catch {
                    if let left = restore(claimed, to: source, rename: rename) { kept.append(left) }
                    throw keeping(kept, error)
                }
                return try committed(after: nil, kept: kept)
            }
            // A bind mount shares the device but still refuses the rename;
            // the staged copy moves across it.
            guard errno == EXDEV else { throw failure(.operation_move_item) }
        }

        // Stage on the destination filesystem. Commit only after revalidating
        // both source and confirmed replacement; remove source after commit.
        // A folder's whole tree is compared, not only the folder itself.
        let manifest = identity.isDirectory ? try LinuxTreeManifest.capture(source) : nil
        let stageDirectory = URL(fileURLWithPath: folder)
            .appendingPathComponent(".diskit-move-" + UUID().uuidString).path
        try FileManager.default.createDirectory(atPath: stageDirectory,
            withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        var primary: Error?, didCommit = false
        do {
            let staged = stageDirectory + "/item"
            try interruptibly(boundary) { try $0.copyItem(atPath: source, toPath: staged) }
            try Task.checkCancellation()
            try await revalidate()
            try Task.checkCancellation()
            try identity.revalidate(source)
            try manifest?.revalidate(source)
            try directoryIdentity.revalidate(folder, contents: false)
            try replacement?.revalidate(destination)
            try commit(staged, failing: .operation_commit_move)
            didCommit = true
            // Cancellation after commit is partial success, never silent loss
            // of the fact that the destination now exists.
            try Task.checkCancellation()
            try await revalidate()
            try Task.checkCancellation()
            try identity.revalidate(source)
            try boundary(source)
            try removeSource(source, identity: identity, manifest: manifest, kept: &kept)
        } catch { primary = error }
        // The staging folder holds only the copy. One that survives has
        // changed the disk, so its location is reported.
        do { try FileManager.default.removeItem(atPath: stageDirectory) }
        catch { kept.append(keptItem(stageDirectory, message(for: error))) }
        if let primary, !didCommit { throw keeping(kept, primary) }
        try committed(after: primary, kept: kept)
    }
}
