import DiskitLocalization
import DiskitProductCore
import DiskitScanner
import Foundation
import Glibc
@testable import DiskitLinuxAdapter
import Synchronization
import XCTest

final class GatheredActionsTests: XCTestCase {
    private func fixture() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("diskit-actions-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }
    private func write(_ url: URL, _ text: String = "original") throws {
        try Data(text.utf8).write(to: url)
    }
    private func run(_ action: GatheredAction, _ source: URL, destination: URL? = nil,
                     decide: LinuxGatheredActions.Decide = { _, _, _, _ in .skip },
                     rename: LinuxGatheredActions.Rename = LinuxGatheredActions.systemRename,
                     boundary: LinuxGatheredActions.Boundary = { _ in },
                     trash: [String] = LinuxGatheredActions.systemTrash,
                     link: LinuxGatheredActions.Link = LinuxGatheredActions.systemLink) async throws {
        let identity = try LinuxMutationIdentity.capture(source.path)
        try await LinuxGatheredActions.perform(action: action, source: source.path, identity: identity,
            destination: destination?.path, revalidate: {}, decide: decide, rename: rename, boundary: boundary,
            trash: trash, link: link)
    }
    /// Moves the checked item at `path` to `aside` and puts another in its
    /// place, once, as another process might at the final boundary.
    private static func swapIn(at path: URL, aside: URL, directory: Bool) throws {
        guard !FileManager.default.fileExists(atPath: aside.path) else { return }
        try FileManager.default.moveItem(at: path, to: aside)
        if directory {
            try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false)
            try Data("intruder".utf8).write(to: path.appendingPathComponent("intruder.txt"))
        } else {
            try Data("intruder".utf8).write(to: path)
        }
    }
    /// The intruder at `path` and the checked item, a file or `tree`, at `aside`.
    private func assertBothKept(_ path: URL, aside: URL, directory: Bool,
                                file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(try? String(contentsOf: directory ? path.appendingPathComponent("intruder.txt") : path,
                                   encoding: .utf8), "intruder", file: file, line: line)
        XCTAssertEqual(try? String(contentsOf: directory ? aside.appendingPathComponent("nested/deep.txt") : aside,
                                   encoding: .utf8), "original", file: file, line: line)
    }
    /// A new folder on a filesystem other than `root`'s, for the staged Move.
    private func otherFilesystem(than root: URL) throws -> URL {
        guard access("/dev/shm", W_OK) == 0 else { throw XCTSkip("No writable second filesystem") }
        let folder = URL(fileURLWithPath: "/dev/shm").appendingPathComponent("diskit-actions-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        guard try LinuxMutationIdentity.capture(folder.path).device != LinuxMutationIdentity.capture(root.path).device else {
            try FileManager.default.removeItem(at: folder)
            throw XCTSkip("No distinct filesystem")
        }
        return folder
    }
    /// The system rename, except that the calls `when` selects fail with `code`.
    private func failing(_ code: Int32,
                         when fails: @escaping @Sendable (_ from: String, _ to: String, _ replace: Bool) -> Bool
    ) -> LinuxGatheredActions.Rename {
        { from, to, replace in
            guard !fails(from, to, replace) else { errno = code; return -1 }
            return LinuxGatheredActions.systemRename(from, to, replace)
        }
    }
    private func tree(_ root: URL, _ name: String) throws -> URL {
        let tree = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: tree.appendingPathComponent("nested"), withIntermediateDirectories: true)
        try write(tree.appendingPathComponent("nested/deep.txt"))
        return tree
    }
    private func names(_ folder: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
    }
    /// Appends to `file` at the `changeAt`-th revalidation. A folder Move
    /// through the staged copy revalidates on entry, before the first commit
    /// attempt, after the copy, and after its commit.
    private actor Boundary {
        let changeAt: Int, file: URL
        var count = 0
        init(changeAt: Int, file: URL) { self.changeAt = changeAt; self.file = file }
        func validate() throws {
            count += 1
            guard count == changeAt else { return }
            let handle = try FileHandle(forWritingTo: file)
            try handle.seekToEnd()
            try handle.write(contentsOf: Data(" changed".utf8))
            try handle.close()
        }
    }

    func testPreparedIdentityMustBeTheScannedObject() async throws {
        let scanned = try fixture(), other = try fixture()
        defer { try? FileManager.default.removeItem(at: scanned); try? FileManager.default.removeItem(at: other) }
        try write(scanned.appendingPathComponent("item"))
        try write(other.appendingPathComponent("item"))
        let service = ScanService()
        let handle = try await service.startScan(ScanRequest(
            root: LinuxMetadataAdapter().scanRootToken(atPath: scanned.path),
            progress: ProgressPolicy(emitsChangeNotices: false)))
        scan: for await event in handle.events {
            switch event {
            case .finished, .cancelled, .failed: break scan
            default: continue
            }
        }
        let hierarchy = try await service.projection(HierarchyQuery(
            scan: handle.id, focusedNode: NodeID(rawValue: 0), visibleDepth: 1))
        let node = try XCTUnwrap(hierarchy.items.first { $0.displayName == "item" }?.record.id)
        let target = try await service.inspectionTarget(scan: handle.id, node: node)
        // The target revalidates through its own scan root, so a path built
        // under another root passes that check; the identity check refuses it.
        let foreign = try LinuxGatheredActions.path(for: target, root: other.path)
        try await target.revalidate()
        XCTAssertThrowsError(try LinuxGatheredActions.captureScannedIdentity(foreign, of: target))
        let own = try LinuxGatheredActions.path(for: target, root: scanned.path)
        XCTAssertEqual(try LinuxGatheredActions.captureScannedIdentity(own, of: target),
                       try LinuxMutationIdentity.capture(own))
    }

    func testMoveAndDeterministicKeepBoth() async throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("destination")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let source = root.appendingPathComponent("file.txt")
        try write(source)
        try write(folder.appendingPathComponent("file.txt"), "existing")
        try await run(.move, source, destination: folder) { _, _, _, allowed in
            XCTAssertTrue(allowed); return .keepBoth
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
        XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent("file.txt"), encoding: .utf8), "existing")
        XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent("file copy.txt"), encoding: .utf8), "original")
        try write(source)
        try await run(.move, source, destination: folder) { _, _, _, _ in .keepBoth }
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("file copy 2.txt").path))
    }

    /// Keep Both names follow the copy names the frontend sets for the UI
    /// language.
    func testKeepBothNamesCopiesWithTheFrontendsCopyNames() throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let english = LinuxGatheredActions.copyNames.withLock { $0 }
        defer { LinuxGatheredActions.copyNames.withLock { $0 = english } }
        LinuxGatheredActions.copyNames.withLock { $0 = (suffix: " Kopie", number: " Kopie {number}") }
        let file = root.appendingPathComponent("Bericht.pdf")
        try write(file)
        XCTAssertEqual(try LinuxGatheredActions.keepBothDestination(file.path, directory: false),
                       root.appendingPathComponent("Bericht Kopie.pdf").path)
        try write(root.appendingPathComponent("Bericht Kopie.pdf"))
        XCTAssertEqual(try LinuxGatheredActions.keepBothDestination(file.path, directory: false),
                       root.appendingPathComponent("Bericht Kopie 2.pdf").path)
    }

    func testKeepBothStopsAtANameThatCannotBeInspected() async throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("destination")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        // The name fits, but with the copy suffix it passes NAME_MAX, so
        // inspecting the candidate fails with ENAMETOOLONG.
        let name = String(repeating: "x", count: 252)
        let source = root.appendingPathComponent(name)
        try write(source)
        try write(folder.appendingPathComponent(name), "existing")
        XCTAssertThrowsError(try LinuxGatheredActions.keepBothDestination(
            folder.appendingPathComponent(name).path, directory: false))
        do {
            try await run(.move, source, destination: folder) { _, _, _, _ in .keepBoth }
            XCTFail("an uninspectable copy name must stop the move")
        } catch let error as GatheredActionError { XCTAssertFalse(error.partial) }
        XCTAssertEqual(try String(contentsOf: source, encoding: .utf8), "original")
        XCTAssertEqual(try names(folder), [name])
    }

    func testMoveWithoutNoReplaceSupportStillRefusesExistingNames() async throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("destination")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        // NFS, 9p and many FUSE filesystems reject RENAME_NOREPLACE.
        let unsupported = failing(EINVAL) { _, _, replace in !replace }
        let file = root.appendingPathComponent("file")
        try write(file)
        try await run(.move, file, destination: folder, rename: unsupported)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent("file"), encoding: .utf8), "original")
        // A name that appears after the collision check is still refused; a
        // folder has no fallback and is refused whatever the name.
        let other = root.appendingPathComponent("other")
        try write(other, "new")
        try write(folder.appendingPathComponent("taken"), "existing")
        let otherTree = try tree(root, "other-tree")
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("taken-tree"),
                                                withIntermediateDirectories: false)
        for (from, to, directory, expected) in [(other, "taken", false, EEXIST),
                                                (otherTree, "taken-tree", true, EOPNOTSUPP)] {
            var kept: [ProductMessage] = []
            let result = LinuxGatheredActions.renameNoReplace(from.path, folder.appendingPathComponent(to).path,
                                                              directory: directory, rename: unsupported, kept: &kept)
            let code = errno
            XCTAssertEqual(result, -1)
            XCTAssertEqual(code, expected)
            XCTAssertEqual(kept, [])
            XCTAssertTrue(FileManager.default.fileExists(atPath: from.path))
        }
        XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent("taken"), encoding: .utf8), "existing")
        XCTAssertEqual(try names(folder.appendingPathComponent("taken-tree")), [])
    }

    /// A filesystem that rejects RENAME_NOREPLACE with EINVAL, where another
    /// process calls `arrive` with the name just before any replacing rename,
    /// after every absence check. Renames from `crossing` fail with EXDEV, as
    /// across a bind mount.
    private func racing(crossing: String? = nil, _ arrive: @escaping @Sendable (_ to: String) -> Void)
        -> LinuxGatheredActions.Rename {
        { from, to, replace in
            if from == crossing { errno = EXDEV; return -1 }
            guard replace else { errno = EINVAL; return -1 }
            arrive(to)
            return LinuxGatheredActions.systemRename(from, to, true)
        }
    }

    func testANoReplaceFolderMoveNeverReplacesAnArrival() async throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("destination")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let source = try tree(root, "tree")
        // A folder renamed over an empty folder replaces it. The plain Move
        // commits directly; Keep Both commits through the staged copy.
        for (keepBoth, name) in [(false, "tree"), (true, "tree copy")] {
            if keepBoth {
                try FileManager.default.createDirectory(at: folder.appendingPathComponent("tree"),
                                                        withIntermediateDirectories: false)
            }
            let rename = racing(crossing: keepBoth ? source.path : nil) { _ = mkdir($0, 0o700) }
            do {
                try await run(.move, source, destination: folder, decide: { _, _, _, _ in .keepBoth },
                              rename: rename)
                XCTFail("a no-replace folder Move must never replace an arrival")
            } catch let error as GatheredActionError {
                XCTAssertFalse(error.partial)
                XCTAssertTrue(error.description.hasSuffix(String(cString: strerror(EOPNOTSUPP))), error.description)
            }
            XCTAssertEqual(try String(contentsOf: source.appendingPathComponent("nested/deep.txt"), encoding: .utf8),
                           "original")
            XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent(name + "/nested").path))
            XCTAssertEqual(try names(folder), keepBoth ? ["tree"] : [])
        }
    }

    func testANoReplaceFileMoveWithoutHardLinksNeverReplacesAnArrival() throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("file")
        let target = root.appendingPathComponent("target")
        try write(source)
        let rename = racing { _ = try? Data("new arrival".utf8).write(to: URL(fileURLWithPath: $0)) }
        // Filesystems without hard links refuse link with EPERM or EOPNOTSUPP;
        // a file at its link limit gets EMLINK.
        for code in [EPERM, EOPNOTSUPP, EMLINK] {
            var kept: [ProductMessage] = []
            let result = LinuxGatheredActions.renameNoReplace(source.path, target.path, directory: false,
                rename: rename, link: { _, _ in errno = code; return -1 }, kept: &kept)
            let error = errno
            XCTAssertEqual(result, -1)
            XCTAssertEqual(error, EOPNOTSUPP)
            XCTAssertEqual(kept, [])
            XCTAssertEqual(try String(contentsOf: source, encoding: .utf8), "original")
            XCTAssertNotEqual(try? String(contentsOf: target, encoding: .utf8), "original")
        }
    }

    /// Without RENAME_NOREPLACE a file is linked to its new name and then
    /// unlinked from the old one. When that unlink fails, the new name is
    /// unlinked again only while it is still the source's link: an item
    /// renamed over the link meanwhile stays where it is, and the outcome is
    /// partial, naming where it stays.
    func testANoReplaceRollbackRemovesOnlyItsOwnLink() async throws {
        guard geteuid() != 0 else { throw XCTSkip("Folder permissions do not restrict root") }
        let root = try fixture()
        let locked = root.appendingPathComponent("locked"), sealed = root.appendingPathComponent("sealed")
        let folder = root.appendingPathComponent("destination")
        defer {
            for path in [locked, sealed, folder] { _ = chmod(path.path, 0o700) }
            try? FileManager.default.removeItem(at: root)
        }
        for path in [locked, sealed, folder] {
            try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false)
        }
        let source = locked.appendingPathComponent("file")
        let intruder = root.appendingPathComponent("intruder")
        try write(source)
        // The source's folder refuses the unlink that would finish the rename.
        XCTAssertEqual(chmod(locked.path, 0o500), 0)
        let unsupported = failing(EINVAL) { _, _, replace in !replace }
        /// The kept items of a rename of `source` to `target` whose link is
        /// made for real, after which `after` acts on the new name.
        func rollback(to target: URL, after: @escaping @Sendable (_ to: String) -> Void,
                      line: UInt = #line) -> [ProductMessage] {
            var kept: [ProductMessage] = []
            let result = LinuxGatheredActions.renameNoReplace(source.path, target.path, directory: false,
                rename: unsupported, link: { from, to in
                    guard Glibc.link(from, to) == 0 else { return -1 }
                    after(to)
                    return 0
                }, kept: &kept)
            let code = errno
            XCTAssertEqual(result, -1, line: line)
            XCTAssertEqual(code, EACCES, line: line)
            XCTAssertEqual(try? String(contentsOf: source, encoding: .utf8), "original", line: line)
            return kept
        }
        // The new name is still the link: it is removed.
        let target = root.appendingPathComponent("target")
        XCTAssertEqual(rollback(to: target) { _ in }, [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
        // Another item was renamed over the link: it stays, reported as changed.
        try write(intruder, "intruder")
        XCTAssertEqual(rollback(to: target) { XCTAssertEqual(Glibc.rename(intruder.path, $0), 0) },
                       [ProductMessage(.operation_kept_item, arguments: ["path": target.path],
                                       messages: ["detail": ProductMessage(.operation_changed)])])
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "intruder")
        // The link's folder refuses its removal: it stays, reported with the
        // system's reason.
        let held = sealed.appendingPathComponent("target")
        XCTAssertEqual(rollback(to: held) { _ in XCTAssertEqual(chmod(sealed.path, 0o500), 0) },
                       [ProductMessage(.operation_kept_item, arguments: ["path": held.path], messages: [
                           "detail": ProductMessage(.error_system_text, arguments: ["detail": String(cString: strerror(EACCES))])])])
        XCTAssertEqual(try String(contentsOf: held, encoding: .utf8), "original")

        // Through a Move, whose claimed item cannot be unlinked once another
        // item replaces its link at the destination: that item stays, the
        // source goes back, and the outcome is partial.
        let moved = root.appendingPathComponent("moved")
        // The Move names the destination through the folder's resolved path.
        let destination = folder.resolvingSymlinksInPath().appendingPathComponent("moved")
        try write(moved)
        try write(intruder, "intruder")
        do {
            try await run(.move, moved, destination: folder, rename: { from, to, replace in
                guard replace else {
                    // The put-back that follows the failure may finish.
                    if to == moved.path { _ = chmod(folder.path, 0o700) }
                    errno = EINVAL
                    return -1
                }
                return LinuxGatheredActions.systemRename(from, to, replace)
            }, link: { from, to in
                guard Glibc.link(from, to) == 0 else { return -1 }
                XCTAssertEqual(Glibc.rename(intruder.path, to), 0)
                XCTAssertEqual(chmod(folder.path, 0o500), 0)
                return 0
            })
            XCTFail("a Move whose rename cannot finish must fail")
        } catch let error as GatheredActionError {
            XCTAssertTrue(error.partial, error.description)
            let detail = error.localizedMessage?.messages?["detail"]
            XCTAssertEqual(error.localizedMessage?.key, .operation_failed, error.description)
            XCTAssertEqual(detail?.messages?["first"]?.key, .operation_move_item, error.description)
            XCTAssertEqual(detail?.messages?["second"],
                           ProductMessage(.operation_kept_item, arguments: ["path": destination.path],
                                          messages: ["detail": ProductMessage(.operation_changed)]), error.description)
        }
        XCTAssertEqual(try String(contentsOf: moved, encoding: .utf8), "original")
        XCTAssertEqual(try String(contentsOf: destination, encoding: .utf8), "intruder")
        XCTAssertEqual(try names(folder), ["moved"])
    }

    func testBindMountRenameRefusalMovesThroughTheStagedCopy() async throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("destination")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let file = root.appendingPathComponent("file")
        try write(file)
        let source = try tree(root, "tree")
        // A bind mount shares st_dev, yet rename across it fails with EXDEV.
        let sources = [file.path, source.path]
        let bindMount = failing(EXDEV) { from, _, _ in sources.contains(from) }
        try await run(.move, file, destination: folder, rename: bindMount)
        try await run(.move, source, destination: folder, rename: bindMount)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
        XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent("tree/nested/deep.txt"), encoding: .utf8),
                       "original")
        XCTAssertEqual(try names(folder), ["file", "tree"])
    }

    func testADeepChangeDuringAStagedFolderMoveKeepsTheSource() async throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("destination")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let deep = root.appendingPathComponent("tree/nested/deep.txt")
        for (changeAt, partial) in [(3, false), (4, true)] {
            let source = try tree(root, "tree")
            let boundary = Boundary(changeAt: changeAt, file: deep)
            do {
                try await LinuxGatheredActions.perform(action: .move, source: source.path,
                    identity: try LinuxMutationIdentity.capture(source.path), destination: folder.path,
                    revalidate: { try await boundary.validate() }, decide: { _, _, _, _ in .skip },
                    rename: failing(EXDEV) { from, _, _ in from == source.path })
                XCTFail("a change beneath the folder must keep its source")
            } catch let error as GatheredActionError { XCTAssertEqual(error.partial, partial) }
            // Only the folder's descendant changed; the source keeps it.
            XCTAssertEqual(try String(contentsOf: deep, encoding: .utf8), "original changed")
            if partial {
                XCTAssertEqual(try names(folder), ["tree"])
                XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent("tree/nested/deep.txt"),
                                          encoding: .utf8), "original")
                try FileManager.default.removeItem(at: folder.appendingPathComponent("tree"))
            } else {
                XCTAssertEqual(try names(folder), [])
            }
            try FileManager.default.removeItem(at: source)
        }
    }

    func testDirectoryMovePreservesHierarchyAndNeverReplacesDirectory() async throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("Archive.v1")
        let folder = root.appendingPathComponent("destination")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("Archive.v1"), withIntermediateDirectories: true)
        try write(source.appendingPathComponent("child"))
        try await run(.move, source, destination: folder) { _, _, directory, allowed in
            XCTAssertTrue(directory); XCTAssertFalse(allowed); return .keepBoth
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("Archive.v1 copy/child").path))
    }

    func testDeleteRequiresDecisionAndSourceRevalidationAfterPrompt() async throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("file")
        try write(source)
        do {
            try await run(.delete, source) { kind, _, _, _ in
                XCTAssertEqual(kind, .delete)
                XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
                return .skip
            }
            XCTFail("skip must remain distinct")
        } catch let error as GatheredActionError { XCTAssertTrue(error.skipped) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
        do {
            try await run(.delete, source) { _, _, _, _ in
                try Data("replacement with different contents".utf8).write(to: source)
                return .delete
            }
            XCTFail("changed source must survive")
        } catch {}
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
        try await run(.delete, source) { _, _, _, _ in .delete }
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
    }

    func testReplacementRevalidatesDestinationAfterPrompt() async throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("destination")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let source = root.appendingPathComponent("file")
        let destination = folder.appendingPathComponent("file")
        try write(source); try write(destination, "existing")
        do {
            try await run(.move, source, destination: folder) { _, _, _, _ in
                try Data("changed destination".utf8).write(to: destination)
                return .replace
            }
            XCTFail("changed destination must not be replaced")
        } catch {}
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
        XCTAssertEqual(try String(contentsOf: destination, encoding: .utf8), "changed destination")
        try await run(.move, source, destination: folder) { _, _, _, _ in .replace }
        XCTAssertEqual(try String(contentsOf: destination, encoding: .utf8), "original")
    }

    func testSelfMoveAndSymbolicLinksAreRejected() async throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("folder")
        let nested = source.appendingPathComponent("nested")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        do { try await run(.move, source, destination: nested); XCTFail("self move") } catch {}
        let link = root.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: source)
        XCTAssertThrowsError(try LinuxMutationIdentity.capture(link.path))
        let outside = root.appendingPathComponent("outside.txt")
        try write(outside)
        try FileManager.default.createSymbolicLink(at: source.appendingPathComponent("external-link"), withDestinationURL: outside)
        try await run(.delete, source) { _, _, directory, _ in
            XCTAssertTrue(directory); return .delete
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
        XCTAssertEqual(try String(contentsOf: outside, encoding: .utf8), "original")
    }

    func testCancellationDuringFinalRevalidationNeverDeletes() async throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("cancel.bin")
        try write(source)
        let identity = try LinuxMutationIdentity.capture(source.path)
        let task = Task {
            try await LinuxGatheredActions.perform(action: .delete, source: source.path,
                identity: identity, destination: nil, revalidate: {
                    withUnsafeCurrentTask { $0?.cancel() }
                }, decide: { _, _, _, _ in .delete })
        }
        do { try await task.value; XCTFail("cancelled validation must not mutate") }
        catch is CancellationError {} catch { XCTFail("unexpected \(error)") }
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
    }

    func testNewDestinationCollisionIsNeverOverwritten() async throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source.txt")
        let destination = root.appendingPathComponent("destination")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        let target = destination.appendingPathComponent("source.txt")
        try write(source)
        let identity = try LinuxMutationIdentity.capture(source.path)
        actor Boundary {
            var count = 0
            func validate(_ target: URL) throws {
                count += 1
                if count == 2 { try Data("new arrival".utf8).write(to: target) }
            }
        }
        let boundary = Boundary()
        do {
            try await LinuxGatheredActions.perform(action: .move, source: source.path,
                identity: identity, destination: destination.path,
                revalidate: { try await boundary.validate(target) }, decide: { _, _, _, _ in .replace })
            XCTFail("new arrival must not be overwritten")
        } catch {}
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "new arrival")
    }

    func testCrossFilesystemMoveAndPartialSourceRemoval() async throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        guard access("/dev/shm", W_OK) == 0 else { throw XCTSkip("No writable second filesystem") }
        let destination = URL(fileURLWithPath: "/dev/shm").appendingPathComponent("diskit-actions-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: destination) }
        let source = root.appendingPathComponent("file")
        try write(source)
        let identity = try LinuxMutationIdentity.capture(source.path)
        guard identity.device != (try LinuxMutationIdentity.capture(destination.path)).device else { throw XCTSkip("No distinct filesystem") }
        try await run(.move, source, destination: destination)
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
        XCTAssertEqual(try String(contentsOf: destination.appendingPathComponent("file"), encoding: .utf8), "original")
        try write(source, "new")
        let changedIdentity = try LinuxMutationIdentity.capture(source.path)
        do {
            try await LinuxGatheredActions.perform(action: .move, source: source.path, identity: changedIdentity,
                destination: destination.path, revalidate: {
                    if (try? String(contentsOf: destination.appendingPathComponent("file"), encoding: .utf8)) == "new" {
                        throw GatheredActionError("Injected source removal failure after commit")
                    }
                }, decide: { _, _, _, _ in .replace })
            XCTFail("partial outcome required")
        } catch let error as GatheredActionError { XCTAssertTrue(error.partial) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
        XCTAssertEqual(try String(contentsOf: destination.appendingPathComponent("file"), encoding: .utf8), "new")
    }

    func testDeleteNeverRemovesAnItemSwappedInAtTheFinalBoundary() async throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let aside = root.appendingPathComponent("aside")
        for directory in [false, true] {
            let source = directory ? try tree(root, "tree") : root.appendingPathComponent("file")
            if !directory { try write(source) }
            do {
                try await run(.delete, source, decide: { _, _, _, _ in .delete }, boundary: { path in
                    if path == source.path { try GatheredActionsTests.swapIn(at: source, aside: aside, directory: directory) }
                })
                XCTFail("an item swapped in at the final boundary must not be deleted")
            } catch let error as GatheredActionError { XCTAssertFalse(error.partial, error.description) }
            assertBothKept(source, aside: aside, directory: directory)
            XCTAssertEqual(try names(root), ["aside", source.lastPathComponent])
            try FileManager.default.removeItem(at: source)
            try FileManager.default.removeItem(at: aside)
        }
    }

    func testMoveNeverMovesAnItemSwappedInAtTheFinalBoundary() async throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("destination")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let aside = root.appendingPathComponent("aside")
        for directory in [false, true] {
            let source = directory ? try tree(root, "tree") : root.appendingPathComponent("file")
            if !directory { try write(source) }
            do {
                try await run(.move, source, destination: folder, boundary: { path in
                    if path == source.path { try GatheredActionsTests.swapIn(at: source, aside: aside, directory: directory) }
                })
                XCTFail("an item swapped in at the final boundary must not be moved")
            } catch let error as GatheredActionError { XCTAssertFalse(error.partial, error.description) }
            assertBothKept(source, aside: aside, directory: directory)
            XCTAssertEqual(try names(folder), [])
            XCTAssertEqual(try names(root), ["aside", "destination", source.lastPathComponent])
            try FileManager.default.removeItem(at: source)
            try FileManager.default.removeItem(at: aside)
        }
    }

    /// gio trashes a pathname, so Trash checks the item after the final
    /// boundary. The fixture sits beside this file, on the home folder's
    /// filesystem, with XDG_DATA_HOME inside it, so anything gio does trash
    /// stays in the fixture's own Trash.
    func testTrashNeverTrashesAnItemSwappedInAtTheFinalBoundary() async throws {
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/gio") else { throw XCTSkip("gio is unavailable") }
        let base = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent(".diskit-trash-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: base) }
        let previous = getenv("XDG_DATA_HOME").map { String(cString: $0) }
        setenv("XDG_DATA_HOME", base.appendingPathComponent("desktop-data").path, 1)
        defer { if let previous { setenv("XDG_DATA_HOME", previous, 1) } else { unsetenv("XDG_DATA_HOME") } }
        for directory in [false, true] {
            let root = base.appendingPathComponent(directory ? "folder" : "file")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
            let source = directory ? try tree(root, "tree") : root.appendingPathComponent("file")
            if !directory { try write(source) }
            let aside = root.appendingPathComponent("aside")
            do {
                try await run(.trash, source, boundary: { path in
                    if path == source.path { try GatheredActionsTests.swapIn(at: source, aside: aside, directory: directory) }
                })
                XCTFail("an item swapped in at the final boundary must not be trashed")
            } catch let error as GatheredActionError {
                XCTAssertEqual(error.localizedMessage?.key, .operation_changed, error.description)
            }
            assertBothKept(source, aside: aside, directory: directory)
            XCTAssertEqual(try names(root), ["aside", source.lastPathComponent])
        }
    }

    /// A Trash command in `root` that reports the item on standard error,
    /// records its process ID in `started`, and then runs `then`.
    private func trashCommand(_ root: URL, then: String) throws -> (command: [String], started: URL) {
        let script = root.appendingPathComponent("trash.sh")
        try write(script, """
            echo "cannot trash $1" >&2
            echo $$ > "$0.tmp" && mv "$0.tmp" "$0.pid"
            \(then)

            """)
        return (["/bin/sh", script.path], URL(fileURLWithPath: script.path + ".pid"))
    }
    /// The process ID a `trashCommand` child recorded, if it got that far.
    private func recordedProcess(_ started: URL) -> pid_t? {
        (try? String(contentsOf: started, encoding: .utf8)).flatMap {
            pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }
    /// Counts calls from a boundary, which may run on any thread.
    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        var count: Int { lock.withLock { value } }
        func next() -> Int { lock.withLock { value += 1; return value } }
    }
    /// A new folder in `root` that holds only the files `names`.
    private func flatFolder(_ root: URL, _ names: [String]) throws -> URL {
        let folder = root.appendingPathComponent("tree")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        for name in names { try write(folder.appendingPathComponent(name)) }
        return folder
    }

    /// The child sleeps far longer than the test waits, so only its end
    /// under cancellation lets the Trash finish. Cancelled once it is
    /// stalling, and, through the boundary, before it starts.
    func testCancellingATrashWhoseChildStallsEndsTheChild() async throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("file")
        try write(source)
        let identity = try LinuxMutationIdentity.capture(source.path)
        let (command, started) = try trashCommand(root, then: "exec sleep 600")
        for early in [false, true] {
            try? FileManager.default.removeItem(at: started)
            let finished = expectation(description: "the Trash ends once cancelled")
            let task = Task {
                defer { finished.fulfill() }
                try await LinuxGatheredActions.perform(action: .trash, source: source.path, identity: identity,
                    destination: nil, revalidate: {}, decide: { _, _, _, _ in .skip },
                    rename: LinuxGatheredActions.systemRename,
                    boundary: { _ in if early { withUnsafeCurrentTask { $0?.cancel() } } }, trash: command)
            }
            if !early {
                // Waits up to a minute for the child to reach its stall.
                var waits = 0
                while recordedProcess(started) == nil, waits < 3000 {
                    try await Task.sleep(nanoseconds: 20_000_000)
                    waits += 1
                }
                XCTAssertNotNil(recordedProcess(started), "the child never started")
                task.cancel()
            }
            let stopped = await XCTWaiter().fulfillment(of: [finished], timeout: 60) == .completed
            if !stopped {
                XCTFail("a cancelled Trash kept waiting for its child")
                // The child is still running; ending it lets the Trash, and
                // this test, finish.
                if let child = recordedProcess(started) { kill(child, SIGKILL) }
            }
            do {
                try await task.value
                XCTFail("an interrupted Trash must not report success")
            } catch let error as GatheredActionError {
                // The item may or may not have reached the Trash.
                XCTAssertTrue(error.partial, error.description)
            } catch { XCTFail("unexpected \(error)") }
            if stopped, let child = recordedProcess(started) {
                // Reaped, not left as a zombie, which would still take a signal.
                let reaped = kill(child, 0) == -1 && errno == ESRCH
                XCTAssertTrue(reaped, "the child was not reaped")
            }
            XCTAssertEqual(try String(contentsOf: source, encoding: .utf8), "original")
        }
    }

    func testTrashReportsItsChildsDiagnosticsAndStatus() async throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("file")
        try write(source)
        do {
            try await run(.trash, source, trash: try trashCommand(root, then: "exit 3").command)
            XCTFail("a failed Trash child must be reported")
        } catch let error as GatheredActionError {
            XCTAssertFalse(error.partial, error.description)
            XCTAssertEqual(error.localizedMessage?.key, .operation_trash_failed, error.description)
            XCTAssertTrue(error.description.contains("cannot trash " + source.path), error.description)
        }
        try await run(.trash, source, trash: try trashCommand(root, then: "exit 0").command)
        do {
            try await run(.trash, source, trash: [root.appendingPathComponent("missing").path])
            XCTFail("a missing Trash command must be reported")
        } catch let error as GatheredActionError {
            XCTAssertEqual(error.localizedMessage?.key, .operation_trash_unavailable, error.description)
        }
        XCTAssertEqual(try String(contentsOf: source, encoding: .utf8), "original")
    }

    func testCancellingAStagedCopyStopsBetweenFilesAndRemovesTheStage() async throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("destination")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let files = ["a", "b", "c", "d", "e"]
        let source = try flatFolder(root, files)
        let identity = try LinuxMutationIdentity.capture(source.path)
        // A bind mount's rename refusal sends the Move through the staged copy.
        let bindMount = failing(EXDEV) { from, _, _ in from == source.path }
        let staged = Counter()
        let task = Task {
            try await LinuxGatheredActions.perform(action: .move, source: source.path, identity: identity,
                destination: folder.path, revalidate: {}, decide: { _, _, _, _ in .skip }, rename: bindMount,
                boundary: { path in
                    guard path.contains("/.diskit-move-"),
                          files.contains(URL(fileURLWithPath: path).lastPathComponent) else { return }
                    // Cancelled as the second file is about to be staged.
                    if staged.next() == 2 { withUnsafeCurrentTask { $0?.cancel() } }
                })
        }
        do { try await task.value; XCTFail("a cancelled staged copy must not move the item") }
        catch is CancellationError {} catch { XCTFail("unexpected \(error)") }
        XCTAssertEqual(staged.count, 2, "the copy went on to later files")
        XCTAssertEqual(try names(source), files)
        XCTAssertEqual(try names(folder), [])
        XCTAssertEqual(try names(root), ["destination", "tree"])
    }

    func testCancellingAFolderDeleteKeepsTheRestAsAPartialOutcome() async throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let files = ["a", "b", "c", "d", "e"]
        let source = try flatFolder(root, files)
        let identity = try LinuxMutationIdentity.capture(source.path)
        let removed = Counter()
        let task = Task {
            try await LinuxGatheredActions.perform(action: .delete, source: source.path, identity: identity,
                destination: nil, revalidate: {}, decide: { _, _, _, _ in .delete },
                rename: LinuxGatheredActions.systemRename, boundary: { path in
                    guard path.contains("/.diskit-claim-"),
                          files.contains(URL(fileURLWithPath: path).lastPathComponent) else { return }
                    // Cancelled as the second file is about to be removed.
                    if removed.next() == 2 { withUnsafeCurrentTask { $0?.cancel() } }
                })
        }
        do { try await task.value; XCTFail("a cancelled folder Delete must not report success") }
        catch let error as GatheredActionError {
            XCTAssertTrue(error.partial, error.description)
            XCTAssertEqual(error.localizedMessage?.key, .operation_delete_failed, error.description)
        } catch { XCTFail("unexpected \(error)") }
        // The folder is back under its name with every file not yet removed.
        XCTAssertEqual(removed.count, 2, "the removal went on to later files")
        XCTAssertEqual(try names(source).count, files.count - 2)
        XCTAssertEqual(try names(root), ["tree"])
    }

    func testCancelledFolderRemovalRemovesNothingMore() async throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let source = try tree(root, "tree")
        let manifest = try LinuxTreeManifest.capture(source.path)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try manifest.remove(source.path)
        }
        do { _ = try await task.value; XCTFail("a cancelled removal must stop") }
        catch is CancellationError {} catch { XCTFail("unexpected \(error)") }
        XCTAssertEqual(try String(contentsOf: source.appendingPathComponent("nested/deep.txt"), encoding: .utf8),
                       "original")
    }

    /// Replaces `folder/file` after a file has arrived there, past the last
    /// check of the confirmed one, which is moved to `folder/replaced`.
    private func replaceAfterArrival(_ root: URL, _ folder: URL) async throws {
        let source = root.appendingPathComponent("file")
        let destination = folder.appendingPathComponent("file")
        let replaced = folder.appendingPathComponent("replaced")
        try write(source); try write(destination, "existing")
        do {
            try await run(.move, source, destination: folder, decide: { _, _, _, _ in .replace }, boundary: { path in
                guard path == destination.path, !FileManager.default.fileExists(atPath: replaced.path) else { return }
                try FileManager.default.moveItem(at: destination, to: replaced)
                try Data("new arrival".utf8).write(to: destination)
            })
            XCTFail("a file that arrives at the final boundary must not be replaced")
        } catch let error as GatheredActionError { XCTAssertFalse(error.partial, error.description) }
        XCTAssertEqual(try String(contentsOf: destination, encoding: .utf8), "new arrival")
        XCTAssertEqual(try String(contentsOf: replaced, encoding: .utf8), "existing")
        XCTAssertEqual(try String(contentsOf: source, encoding: .utf8), "original")
        XCTAssertEqual(try names(folder), ["file", "replaced"])
    }

    func testReplaceNeverOverwritesAFileThatArrivesAtTheFinalBoundary() async throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("destination")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try await replaceAfterArrival(root, folder)
        XCTAssertEqual(try names(root), ["destination", "file"])
    }

    func testStagedReplaceNeverOverwritesAFileThatArrivesAtTheFinalBoundary() async throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let folder = try otherFilesystem(than: root); defer { try? FileManager.default.removeItem(at: folder) }
        try await replaceAfterArrival(root, folder)
        XCTAssertEqual(try names(root), ["file"])
    }

    func testStagedMoveNeverRemovesAnItemSwappedInAfterCommit() async throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let folder = try otherFilesystem(than: root); defer { try? FileManager.default.removeItem(at: folder) }
        let aside = root.appendingPathComponent("aside")
        // A swapped file, a swapped folder, and an entry added to the folder.
        for (directory, late) in [(false, false), (true, false), (true, true)] {
            let source = directory ? try tree(root, "tree") : root.appendingPathComponent("file")
            if !directory { try write(source) }
            do {
                try await run(.move, source, destination: folder, boundary: { path in
                    guard path == source.path else { return }
                    if late {
                        try Data("late".utf8).write(to: source.appendingPathComponent("late.txt"))
                    } else {
                        try GatheredActionsTests.swapIn(at: source, aside: aside, directory: directory)
                    }
                })
                XCTFail("the source path must keep what arrived after the commit")
            } catch let error as GatheredActionError { XCTAssertTrue(error.partial, error.description) }
            let name = source.lastPathComponent
            XCTAssertEqual(try String(contentsOf: directory ? folder.appendingPathComponent("tree/nested/deep.txt")
                                      : folder.appendingPathComponent("file"), encoding: .utf8), "original")
            XCTAssertEqual(try names(folder), [name])
            if late {
                XCTAssertEqual(try names(source), ["late.txt", "nested"])
                XCTAssertEqual(try String(contentsOf: source.appendingPathComponent("nested/deep.txt"), encoding: .utf8),
                               "original")
                XCTAssertEqual(try names(root), [name])
            } else {
                assertBothKept(source, aside: aside, directory: directory)
                XCTAssertEqual(try names(root), ["aside", name])
                try FileManager.default.removeItem(at: aside)
            }
            try FileManager.default.removeItem(at: source)
            try FileManager.default.removeItem(at: folder.appendingPathComponent(name))
        }
    }

    func testAStagingFolderThatSurvivesIsReportedAsPartial() async throws {
        guard geteuid() != 0 else { throw XCTSkip("Folder permissions do not restrict root") }
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let folder = try otherFilesystem(than: root)
        defer {
            for name in (try? names(folder)) ?? [] where name.hasPrefix(".diskit-move-") {
                _ = chmod(folder.appendingPathComponent(name + "/blocker").path, 0o700)
            }
            try? FileManager.default.removeItem(at: folder)
        }
        /// Puts a folder that cannot be emptied in the staging folder.
        let block: @Sendable (_ stage: URL) throws -> Void = { stage in
            let blocker = stage.appendingPathComponent("blocker")
            try FileManager.default.createDirectory(at: blocker, withIntermediateDirectories: false)
            try Data("blocker".utf8).write(to: blocker.appendingPathComponent("file"))
            guard chmod(blocker.path, 0o500) == 0 else { throw POSIXError(.EPERM) }
        }
        let stagePrefix = folder.path + "/.diskit-move-"
        // After a successful commit and source removal.
        let source = root.appendingPathComponent("file")
        try write(source)
        do {
            try await run(.move, source, destination: folder, boundary: { path in
                guard path == source.path else { return }
                let stage = try FileManager.default.contentsOfDirectory(atPath: folder.path)
                    .first { $0.hasPrefix(".diskit-move-") }
                try block(folder.appendingPathComponent(try XCTUnwrap(stage)))
            })
            XCTFail("a staging folder that survives must be reported")
        } catch let error as GatheredActionError {
            XCTAssertTrue(error.partial, error.description)
            XCTAssertTrue(error.description.contains(stagePrefix), error.description)
            // Catalog messages, not text joined in code.
            XCTAssertEqual(error.localizedMessage?.key, .operation_partial_move, error.description)
            XCTAssertEqual(error.localizedMessage?.messages?["detail"]?.key, .operation_kept_item, error.description)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
        XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent("file"), encoding: .utf8), "original")
        // After a failed commit, whose error is kept.
        let other = root.appendingPathComponent("other")
        try write(other)
        let failingCommit: LinuxGatheredActions.Rename = { from, to, replace in
            guard from.hasSuffix("/item") else { return LinuxGatheredActions.systemRename(from, to, replace) }
            try? block(URL(fileURLWithPath: from).deletingLastPathComponent())
            errno = EACCES
            return -1
        }
        do {
            try await run(.move, other, destination: folder, rename: failingCommit)
            XCTFail("a failed commit must be reported")
        } catch let error as GatheredActionError {
            XCTAssertTrue(error.partial, error.description)
            XCTAssertTrue(error.description.contains(String(cString: strerror(EACCES))), error.description)
            XCTAssertTrue(error.description.contains(stagePrefix), error.description)
            let detail = error.localizedMessage?.messages?["detail"]
            XCTAssertEqual(error.localizedMessage?.key, .operation_failed, error.description)
            XCTAssertEqual(detail?.key, .list_join_sentence, error.description)
            XCTAssertEqual(detail?.messages?["first"]?.key, .operation_commit_move, error.description)
            XCTAssertEqual(detail?.messages?["second"]?.key, .operation_kept_item, error.description)
        }
        XCTAssertEqual(try String(contentsOf: other, encoding: .utf8), "original")
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("other").path))
    }

    func testFolderRemovalKeepsWhatItsManifestDoesNotRecord() throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let source = try tree(root, "tree")
        try write(source.appendingPathComponent("changed.txt"))
        try write(source.appendingPathComponent("copied.txt"))
        let manifest = try LinuxTreeManifest.capture(source.path)
        // After the last comparison, an entry is added and another changes.
        try write(source.appendingPathComponent("nested/late.txt"), "late")
        try write(source.appendingPathComponent("changed.txt"), "changed")
        XCTAssertFalse(try manifest.remove(source.path))
        XCTAssertEqual(try names(source), ["changed.txt", "nested"])
        XCTAssertEqual(try names(source.appendingPathComponent("nested")), ["late.txt"])
        // A tree that still matches is removed whole.
        let other = try tree(root, "other")
        XCTAssertTrue(try LinuxTreeManifest.capture(other.path).remove(other.path))
        XCTAssertEqual(try names(root), ["tree"])
    }
}
