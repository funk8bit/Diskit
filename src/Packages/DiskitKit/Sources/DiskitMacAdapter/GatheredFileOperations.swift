import Darwin
import DiskitLocalization
import DiskitScanner
import Foundation

/// A Gather item that was skipped, changed the disk only in part, or failed
/// for a reason this adapter knows. The app renders `message`.
public struct MacGatheredFileError: Error, Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case skipped
        case partial
        case failed
    }

    public let kind: Kind
    public let message: ProductMessage

    public init(_ kind: Kind, _ message: ProductMessage) {
        self.kind = kind
        self.message = message
    }
}

public enum MacGatheredMoveCollisionDecision: Equatable, Sendable {
    case replace
    case skip
    case keepBoth
}

/// A prepared Move. Replace carries the destination identity captured when
/// the replacement was confirmed.
public enum MacGatheredMoveExecution: Sendable {
    case move(URL)
    case replace(URL, MacNativeGatheredFileIdentity)
}

public struct MacNativeGatheredFileIdentity: Equatable, Sendable {
    let device: UInt64
    let inode: UInt64
    let size: Int64
    let modifiedSeconds: Int
    let modifiedNanoseconds: Int
    let changedSeconds: Int
    let changedNanoseconds: Int
}

/// Stops a FileManager removal before the next item once the task is
/// cancelled, keeping the cancellation, as the Linux adapter's Interruption
/// does. `boundary` runs before each item with its URL.
private final class RemovalInterruption: NSObject, FileManagerDelegate, @unchecked Sendable {
    private let boundary: @Sendable (URL) throws -> Void
    private(set) var failure: Error?

    init(_ boundary: @escaping @Sendable (URL) throws -> Void) { self.boundary = boundary }

    func fileManager(_ fileManager: FileManager, shouldRemoveItemAt url: URL) -> Bool {
        guard failure == nil else { return false }
        do { try Task.checkCancellation(); try boundary(url) } catch { failure = error }
        return failure == nil
    }
}

public enum MacNativeGatheredFileOperation {
    static func replacementIdentity(of destination: URL, regularFileOnly: Bool = true) throws
        -> MacNativeGatheredFileIdentity
    {
        var status = stat()
        let result: Int32 = destination.withUnsafeFileSystemRepresentation { path in
            guard let path else {
                errno = EINVAL
                return Int32(-1)
            }
            return lstat(path, &status)
        }
        guard result == 0 else {
            throw CocoaError(
                .fileReadUnknown,
                userInfo: [
                    NSFilePathErrorKey: destination.path,
                    NSUnderlyingErrorKey: POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO),
                ]
            )
        }
        guard !regularFileOnly || status.st_mode & S_IFMT == S_IFREG else {
            throw MacGatheredFileError(.failed, ProductMessage(.operation_macos_regular_replacement))
        }
        return MacNativeGatheredFileIdentity(
            device: UInt64(status.st_dev),
            inode: UInt64(status.st_ino),
            size: status.st_size,
            modifiedSeconds: status.st_mtimespec.tv_sec,
            modifiedNanoseconds: status.st_mtimespec.tv_nsec,
            changedSeconds: status.st_ctimespec.tv_sec,
            changedNanoseconds: status.st_ctimespec.tv_nsec
        )
    }

    static func revalidateReplacementIdentity(
        _ expected: MacNativeGatheredFileIdentity,
        at destination: URL
    ) throws {
        let current = try replacementIdentity(of: destination)
        guard current == expected else {
            throw MacGatheredFileError(.failed, ProductMessage(.operation_macos_replacement_changed))
        }
    }

    static func moveToTrash(_ source: URL) async throws -> URL {
        try await Task.detached(priority: .utility) {
            var resultingURL: NSURL?
            try MacMetadataAdapter.withDatalessMaterialization {
                try FileManager.default.trashItem(
                    at: source,
                    resultingItemURL: &resultingURL
                )
            }
            guard let resultingURL else {
                throw CocoaError(.fileNoSuchFile)
            }
            return resultingURL as URL
        }.value
    }

    /// A folder is removed depth first, so a failure partway may already have
    /// removed part of it: that outcome is partial, never a plain failure.
    /// A cancellation stops the removal between items; the rest stays under
    /// the folder's name.
    public static func permanentlyDeleteConfirmed(_ source: URL) async throws {
        try await permanentlyDeleteConfirmed(source, boundary: { _ in })
    }

    /// `boundary` is a test seam that runs before each item is removed.
    static func permanentlyDeleteConfirmed(
        _ source: URL,
        boundary: @escaping @Sendable (URL) throws -> Void
    ) async throws {
        try Task.checkCancellation()
        let removal = Task.detached(priority: .utility) {
            var status = stat()
            let isDirectory = lstat(source.path, &status) == 0 && status.st_mode & S_IFMT == S_IFDIR
            let interruption = RemovalInterruption(boundary)
            let manager = FileManager()
            manager.delegate = interruption
            do {
                try manager.removeItem(at: source)
                if let failure = interruption.failure { throw failure }
            } catch {
                let failure = interruption.failure ?? error
                // A cancelled Delete leaves a file whole. A folder may
                // already have lost entries.
                guard isDirectory else { throw failure }
                if failure is CancellationError {
                    throw MacGatheredFileError(.partial, ProductMessage(
                        .operation_delete_failed,
                        messages: ["detail": ProductMessage(.operation_cancelled)]
                    ))
                }
                throw MacGatheredFileError(.partial, ProductMessage(
                    .operation_delete_failed,
                    arguments: ["detail": (failure as NSError).localizedDescription]
                ))
            }
        }
        try await withTaskCancellationHandler {
            try await removal.value
        } onCancel: {
            removal.cancel()
        }
    }

    /// Across volumes a move copies and then removes the source, so a failure
    /// after the destination appeared has changed the disk: that outcome is
    /// partial. A destination that already existed is a plain failure.
    static func move(_ source: URL, to destination: URL) async throws {
        try await Task.detached(priority: .utility) {
            do {
                try MacMetadataAdapter.withDatalessMaterialization {
                    try FileManager.default.moveItem(at: source, to: destination)
                }
            } catch {
                var status = stat()
                guard (error as NSError).code != CocoaError.fileWriteFileExists.rawValue,
                      lstat(destination.path, &status) == 0 else { throw error }
                throw MacGatheredFileError(.partial, ProductMessage(
                    .operation_partial_move,
                    arguments: ["detail": (error as NSError).localizedDescription]
                ))
            }
        }.value
    }

    /// Whether any entry holds this name. The final component is not
    /// followed, so a dangling link occupies its name; only a missing entry
    /// reads as free, and any other lookup failure is thrown.
    static func nameIsOccupied(_ url: URL) throws -> Bool {
        do {
            _ = try replacementIdentity(of: url, regularFileOnly: false)
            return true
        } catch let error as CocoaError where (error.underlying as? POSIXError)?.code == .ENOENT {
            return false
        }
    }

    /// `copyNames` are `operation.copy-suffix` and `operation.copy-number` in
    /// the UI language, which the app supplies.
    static func keepBothDestination(
        for destination: URL,
        isDirectory: Bool = false,
        copyNames: (suffix: String, number: String) = MacGatheredFileActions.englishCopyNames
    ) throws -> URL {
        let directory = destination.deletingLastPathComponent()
        let pathExtension = isDirectory ? "" : destination.pathExtension
        let stem = pathExtension.isEmpty
            ? destination.lastPathComponent
            : destination.deletingPathExtension().lastPathComponent
        var copyNumber = 1
        while true {
            let suffix = copyNumber == 1 ? copyNames.suffix
                : copyNames.number.replacingOccurrences(of: "{number}", with: String(copyNumber))
            var candidate = directory.appendingPathComponent(
                stem + suffix,
                isDirectory: isDirectory
            )
            if !pathExtension.isEmpty {
                candidate.appendPathExtension(pathExtension)
            }
            if try !nameIsOccupied(candidate) {
                return candidate
            }
            copyNumber += 1
        }
    }

    /// `afterCopy` is a test seam that runs with the staged copy's URL once a
    /// cross-volume copy has finished.
    static func replaceByMoving(
        _ source: URL,
        destination: URL,
        expectedDestinationIdentity: MacNativeGatheredFileIdentity,
        afterCopy: @escaping @Sendable (URL) throws -> Void = { _ in }
    ) async throws {
        try await Task.detached(priority: .utility) {
            try MacMetadataAdapter.withDatalessMaterialization {
                try replaceByMovingNow(source, destination: destination,
                                       expectedDestinationIdentity: expectedDestinationIdentity,
                                       afterCopy: afterCopy)
            }
        }.value
    }

    private static func replaceByMovingNow(
        _ source: URL,
        destination: URL,
        expectedDestinationIdentity: MacNativeGatheredFileIdentity,
        afterCopy: (URL) throws -> Void
    ) throws {
        let fileManager = FileManager()
        let sourceValues = try source.resourceValues(forKeys: [.volumeIdentifierKey])
        let destinationValues = try destination.resourceValues(forKeys: [.volumeIdentifierKey])
        if let sourceVolume = sourceValues.volumeIdentifier as? NSObject,
           let destinationVolume = destinationValues.volumeIdentifier as? NSObject,
           sourceVolume == destinationVolume {
            try revalidateReplacementIdentity(
                expectedDestinationIdentity,
                at: destination
            )
            _ = try fileManager.replaceItemAt(
                destination,
                withItemAt: source,
                backupItemName: nil,
                options: [.usingNewMetadataOnly]
            )
            return
        }

        let stagingDirectory = try fileManager.url(
            for: .itemReplacementDirectory,
            in: .userDomainMask,
            appropriateFor: destination,
            create: true
        )
        let staged = stagingDirectory.appendingPathComponent(
            UUID().uuidString,
            isDirectory: false
        )
        var failure: Error?
        var replaced = false
        var sourceKept: ProductMessage?
        do {
            let copied = try replacementIdentity(of: source, regularFileOnly: false)
            try fileManager.copyItem(at: source, to: staged)
            try afterCopy(staged)
            try revalidateReplacementIdentity(
                expectedDestinationIdentity,
                at: destination
            )
            _ = try fileManager.replaceItemAt(
                destination,
                withItemAt: staged,
                backupItemName: nil,
                options: [.usingNewMetadataOnly]
            )
            replaced = true
            sourceKept = removeCopiedSource(source, copied: copied)
        } catch {
            failure = error
        }
        // A staging folder that survives has changed the disk: name it.
        var stagingKept: ProductMessage?
        do {
            try fileManager.removeItem(at: stagingDirectory)
        } catch {
            stagingKept = ProductMessage(.operation_kept_item, arguments: [
                "path": stagingDirectory.path, "detail": (error as NSError).localizedDescription,
            ])
        }
        if !replaced, let failure {
            guard let stagingKept else { throw failure }
            let primary = (failure as? MacGatheredFileError)?.message
                ?? systemText((failure as NSError).localizedDescription)
            throw MacGatheredFileError(.partial, ProductMessage(
                .operation_failed,
                messages: ["detail": ProductMessage(.list_join_sentence, messages: [
                    "first": primary, "second": stagingKept,
                ])]
            ))
        }
        let kept = [sourceKept, stagingKept].compactMap { $0 }
        if let first = kept.first {
            throw MacGatheredFileError(.partial, ProductMessage(
                .operation_macos_partial_replacement,
                messages: ["detail": kept.dropFirst().reduce(first) {
                    ProductMessage(.list_join_sentence, messages: ["first": $0, "second": $1])
                }]
            ))
        }
    }

    /// Removes the source only while it is the object that was copied. The
    /// item at its path is claimed by a rename within its folder, so the
    /// check and the removal act on one object rather than a path resolved
    /// again; any other item is put back. Returns why the source was kept,
    /// or nil once it is removed.
    private static func removeCopiedSource(
        _ source: URL,
        copied: MacNativeGatheredFileIdentity
    ) -> ProductMessage? {
        func lastError() -> String {
            POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO).localizedDescription
        }
        let claimed = source.deletingLastPathComponent()
            .appendingPathComponent(".\(UUID().uuidString)", isDirectory: false)
        guard rename(source.path, claimed.path) == 0 else { return systemText(lastError()) }
        var reason = source.path
        do {
            let current = try replacementIdentity(of: claimed, regularFileOnly: false)
            if current.device == copied.device, current.inode == copied.inode {
                guard unlink(claimed.path) != 0 else { return nil }
                reason = lastError()
            }
        } catch {
            reason = (error as NSError).localizedDescription
        }
        // Put the item back without replacing anything that took its name.
        guard renamex_np(claimed.path, source.path, UInt32(RENAME_EXCL)) == 0 else {
            return ProductMessage(.operation_kept_item, arguments: ["path": claimed.path, "detail": lastError()])
        }
        return systemText(reason)
    }

    /// Text the system supplied, already in the user's language, or a path.
    private static func systemText(_ text: String) -> ProductMessage {
        ProductMessage(.error_system_text, arguments: ["detail": text])
    }
}

public enum MacGatheredFileActions {
    /// Keep Both copy names until the app supplies the UI language's.
    public static let englishCopyNames = (suffix: ProductMessageKey.operation_copy_suffix.english,
                                          number: ProductMessageKey.operation_copy_number.english)

    public static func url(for target: InspectionTarget, under rootURL: URL) throws -> URL {
        var url = rootURL
        for bytes in target.relativePathComponents {
            guard !bytes.isEmpty, !bytes.contains(0), !bytes.contains(47),
                  bytes != [46], bytes != [46, 46] else {
                throw QueryError.inspectionTargetUnavailable
            }
            let component = bytes.withUnsafeBufferPointer { buffer in
                FileManager.default.string(
                    withFileSystemRepresentation: buffer.baseAddress!,
                    length: buffer.count
                )
            }
            url.appendPathComponent(component, isDirectory: false)
        }
        return url
    }

    /// Checks a Move before any change and, on a collision, asks `decide`
    /// with the item's name, whether it is a folder and whether Replace is
    /// allowed. `decide` throws `CancellationError` to cancel the run.
    public static func prepareMove(
        _ source: URL,
        to destinationDirectory: URL,
        sourceIsDirectory: Bool,
        copyNames: (suffix: String, number: String) = englishCopyNames,
        decide: (_ itemName: String, _ isDirectory: Bool, _ allowsReplace: Bool) async throws
            -> MacGatheredMoveCollisionDecision
    ) async throws -> MacGatheredMoveExecution {
        let initialDestination = destinationDirectory.appendingPathComponent(
            source.lastPathComponent,
            isDirectory: sourceIsDirectory
        )
        guard source.standardizedFileURL != initialDestination.standardizedFileURL else {
            throw MacGatheredFileError(.skipped, ProductMessage(.operation_macos_same_folder))
        }
        if sourceIsDirectory {
            let resolvedSource = source.resolvingSymlinksInPath().standardizedFileURL
            let resolvedDirectory = destinationDirectory
                .resolvingSymlinksInPath()
                .standardizedFileURL
            let sourceComponents = resolvedSource.pathComponents
            let destinationComponents = resolvedDirectory.pathComponents
            if destinationComponents.starts(with: sourceComponents) {
                throw MacGatheredFileError(.skipped, ProductMessage(.operation_macos_descendant_move))
            }
        }

        var destination = initialDestination
        if try MacNativeGatheredFileOperation.nameIsOccupied(destination) {
            let replacementIdentity = sourceIsDirectory
                ? nil
                : try? MacNativeGatheredFileOperation.replacementIdentity(of: destination)
            switch try await decide(
                source.lastPathComponent,
                sourceIsDirectory,
                replacementIdentity != nil
            ) {
            case .skip:
                throw MacGatheredFileError(.skipped, ProductMessage(.operation_skipped))
            case .keepBoth:
                destination = try MacNativeGatheredFileOperation.keepBothDestination(
                    for: destination,
                    isDirectory: sourceIsDirectory,
                    copyNames: copyNames
                )
            case .replace:
                guard let replacementIdentity else {
                    throw MacGatheredFileError(.skipped, ProductMessage(.operation_macos_unsafe_replacement))
                }
                return .replace(destination, replacementIdentity)
            }
        }
        return .move(destination)
    }

    public static func executeMove(
        _ source: URL,
        execution: MacGatheredMoveExecution
    ) async throws {
        switch execution {
        case let .move(destination):
            try await MacNativeGatheredFileOperation.move(source, to: destination)
        case let .replace(destination, expectedDestinationIdentity):
            try await MacNativeGatheredFileOperation.replaceByMoving(
                source,
                destination: destination,
                expectedDestinationIdentity: expectedDestinationIdentity
            )
        }
    }

    public static func moveToTrash(_ source: URL) async throws {
        do {
            _ = try await MacNativeGatheredFileOperation.moveToTrash(source)
        } catch {
            let description = (error as NSError).localizedDescription
            throw MacGatheredFileError(.failed, ProductMessage(
                .operation_macos_trash_failed,
                arguments: ["detail": description]
            ))
        }
    }
}
