import CDiskitWindows
import DiskitLocalization
import DiskitProductCore
import DiskitScanner
import Foundation
import Testing
import WinSDK
@testable import DiskitWindowsAdapter

/// Gathered-item actions on disposable fixtures under the temporary folder.
/// Cross-volume Move runs only when `DISKIT_TEST_CROSS_VOLUME_ROOT` names a
/// writable folder on another volume.
@Suite("Windows Gathered actions", .serialized)
struct WindowsGatheredActionsTests {
    // MARK: Binding and identity

    @Test func preparedTargetMustBeTheScannedObject() async throws {
        let scanned = try fixture(), other = try fixture()
        defer { remove(scanned); remove(other) }
        try write(scanned.appendingPathComponent("item.txt"))
        try write(other.appendingPathComponent("item.txt"))
        let scan = try await Scan(scanned)
        let inspection = try await scan.inspection("item.txt")
        // The inspection target revalidates through its own root, so a path
        // under another root passes that; the identity binding refuses it.
        try await inspection.revalidate()
        #expect(throws: GatheredActionError.self) {
            _ = try WindowsGatheredActions.prepare(inspection, root: other.path)
        }
        let target = try WindowsGatheredActions.prepare(inspection, root: scanned.path)
        #expect(!target.isDirectory)
    }

    @Test func linksAndJunctionsAreNotTargets() async throws {
        let root = try fixture(); defer { remove(root) }
        let outside = try fixture(); defer { remove(outside) }
        try WindowsTestJunction.set(on: try folder(root, "link"), target: outside)
        let scan = try await Scan(root)
        let inspection = try await scan.inspection("link")
        #expect(key(of: { _ = try WindowsGatheredActions.prepare(inspection, root: root.path) })
            == .operation_unsupported_kind)
    }

    @Test func aJunctionPlantedAtAnIntermediateFolderIsRefused() async throws {
        let root = try fixture(); defer { remove(root) }
        let file = try folder(root, "a").appendingPathComponent("b.txt")
        try write(file)
        let scan = try await Scan(root)
        let inspection = try await scan.inspection("b.txt")
        let target = try WindowsGatheredActions.prepare(inspection, root: root.path)
        try await inspection.revalidate()

        // The junction reaches the very same file, so a file-ID comparison
        // alone, or a path check, would accept it.
        let real = root.appendingPathComponent("a-real")
        try FileManager.default.moveItem(at: root.appendingPathComponent("a"), to: real)
        try WindowsTestJunction.set(on: try folder(root, "a"), target: real)
        await #expect(throws: (any Error).self) { try await inspection.revalidate() }
        await #expect(throws: (any Error).self) {
            try await run(.delete, target) { _, _, _, _ in .delete }
        }
        #expect(FileManager.default.fileExists(atPath: real.appendingPathComponent("b.txt").path))
    }

    @Test func aFolderMadeAJunctionInPlaceFailsRevalidation() async throws {
        let root = try fixture(); defer { remove(root) }
        let outside = try fixture(); defer { remove(outside) }
        let empty = try folder(root, "empty")
        let scan = try await Scan(root)
        let inspection = try await scan.inspection("empty")
        try await inspection.revalidate()
        // Same file ID, now a junction: the kind and reparse check refuses it.
        try WindowsTestJunction.set(on: empty, target: outside)
        await #expect(throws: (any Error).self) { try await inspection.revalidate() }
    }

    @Test func theFinalCheckComparesVolumeKindAndReparseState() {
        let expected = AdapterInspectionIdentity(high: 0, low: 42)
        func state(volume: UInt64 = 7, directory: Bool = false, attributes: UInt32 = 0x20,
                   tag: UInt32 = 0, pending: Bool = false) -> WindowsObjectState {
            WindowsObjectState(
                identity: WindowsFileIdentity(volumeSerialNumber: volume, fileIDHigh: 0, fileIDLow: 42),
                isDirectory: directory, attributes: attributes, reparseTag: tag, isDeletePending: pending)
        }
        #expect(WindowsInspectionCheck.accepts(state(), volumeSerialNumber: 7, expected: expected))
        // The same file ID on another volume is another object.
        #expect(!WindowsInspectionCheck.accepts(state(volume: 8), volumeSerialNumber: 7, expected: expected))
        // Beneath a crossed mount, the volume the walk verified there.
        #expect(WindowsInspectionCheck.accepts(state(volume: 8), volumeSerialNumber: 8, expected: expected))
        #expect(!WindowsInspectionCheck.accepts(state(pending: true), volumeSerialNumber: 7, expected: expected))
        let folder = state(directory: true, attributes: 0x10)
        #expect(WindowsInspectionCheck.continues(folder, as: folder))
        #expect(!WindowsInspectionCheck.continues(folder, as: state(directory: true, attributes: 0x410,
                                                                    tag: 0xa000_0003)))
        #expect(!WindowsInspectionCheck.continues(folder, as: state()))
        #expect(!WindowsInspectionCheck.continues(folder, as: state(volume: 8, directory: true, attributes: 0x10)))
    }

    // MARK: Move

    @Test func moveAndDeterministicKeepBoth() async throws {
        let root = try fixture(); defer { remove(root) }
        let destination = try folder(root, "destination")
        try write(root.appendingPathComponent("report.txt"))
        try write(destination.appendingPathComponent("report.txt"), "existing")
        try write(destination.appendingPathComponent("report copy.txt"), "existing copy")
        let scan = try await Scan(root)
        let target = try await scan.prepared("report.txt")
        let prompts = Prompts()
        try await run(.move, target, destination: destination) { kind, name, directory, allowed in
            await prompts.record(kind, name, directory, allowed)
            return .keepBoth
        }
        #expect(await prompts.values == ["collision report.txt file replaceable"])
        #expect(try names(destination) == ["report copy 2.txt", "report copy.txt", "report.txt"])
        #expect(try read(destination.appendingPathComponent("report copy 2.txt")) == "original")
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("report.txt").path))
    }

    @Test func copyNamesFollowTheSharedSuffix() {
        func name(_ value: String, directory: Bool = false, number: Int = 1) -> String {
            String(decoding: WindowsGatheredActions.copyName(Array(value.utf16), directory: directory,
                                                            number: number), as: UTF16.self)
        }
        #expect(name("report.txt") == "report copy.txt")
        #expect(name("report.txt", number: 2) == "report copy 2.txt")
        #expect(name("archive.tar.gz") == "archive.tar copy.gz")
        #expect(name("Archive.v1", directory: true) == "Archive.v1 copy")
        #expect(name(".hidden") == ".hidden copy")
        #expect(name("trailing.") == "trailing. copy")
    }

    @Test func aFolderIsNeverReplaced() async throws {
        let root = try fixture(); defer { remove(root) }
        let destination = try folder(root, "destination")
        let source = try folder(root, "Archive.v1")
        try write(source.appendingPathComponent("inner.txt"))
        try write(try folder(destination, "Archive.v1").appendingPathComponent("existing.txt"))
        let scan = try await Scan(root)
        let target = try await scan.prepared("Archive.v1")
        let prompts = Prompts()
        #expect(await key(of: {
            try await run(.move, target, destination: destination) { kind, name, directory, allowed in
                await prompts.record(kind, name, directory, allowed)
                return .replace
            }
        }) == .operation_replace_unavailable)
        #expect(await prompts.values == ["collision Archive.v1 folder kept"])
        #expect(try names(destination.appendingPathComponent("Archive.v1")) == ["existing.txt"])
        try await run(.move, target, destination: destination) { _, _, _, _ in .keepBoth }
        #expect(try names(destination) == ["Archive.v1", "Archive.v1 copy"])
        #expect(try names(destination.appendingPathComponent("Archive.v1 copy")) == ["inner.txt"])
        #expect(!FileManager.default.fileExists(atPath: source.path))
    }

    @Test func replacementRevalidatesTheDestinationAfterThePrompt() async throws {
        let root = try fixture(); defer { remove(root) }
        let destination = try folder(root, "destination")
        let source = root.appendingPathComponent("file.txt")
        let existing = destination.appendingPathComponent("file.txt")
        try write(source); try write(existing, "existing")
        let scan = try await Scan(root)
        let target = try await scan.prepared("file.txt")
        await #expect(throws: (any Error).self) {
            try await run(.move, target, destination: destination) { _, _, _, _ in
                try Data("changed destination".utf8).write(to: existing)
                return .replace
            }
        }
        #expect(try read(source) == "original")
        #expect(try read(existing) == "changed destination")
        try await run(.move, target, destination: destination) { _, _, _, _ in .replace }
        #expect(try read(existing) == "original")
        #expect(try names(destination) == ["file.txt"])
        #expect(!FileManager.default.fileExists(atPath: source.path))
    }

    @Test func aNewCollisionAfterTheCheckIsNeverOverwritten() async throws {
        let root = try fixture(); defer { remove(root) }
        let destination = try folder(root, "destination")
        let source = root.appendingPathComponent("source.txt")
        let arrival = destination.appendingPathComponent("source.txt")
        try write(source)
        let scan = try await Scan(root)
        let target = try await scan.prepared("source.txt")
        let boundary = Boundary { count in
            if count == 2 { try Data("new arrival".utf8).write(to: arrival) }
        }
        await #expect(throws: (any Error).self) {
            try await run(.move, target, destination: destination,
                          boundary: boundary) { _, _, _, _ in .replace }
        }
        #expect(try read(source) == "original")
        #expect(try read(arrival) == "new arrival")
    }

    @Test func selfAndSameFolderMovesAreRefused() async throws {
        let root = try fixture(); defer { remove(root) }
        let source = try folder(root, "folder")
        let nested = try folder(source, "nested")
        try write(root.appendingPathComponent("here.txt"))
        let scan = try await Scan(root)
        let target = try await scan.prepared("folder")
        #expect(await key(of: { try await run(.move, target, destination: nested) }) == .operation_descendant)
        #expect(await key(of: { try await run(.move, target, destination: source) }) == .operation_descendant)
        let file = try await scan.prepared("here.txt")
        do {
            try await run(.move, file, destination: root)
            Issue.record("a move to the same folder must be skipped")
        } catch let error as GatheredActionError {
            #expect(error.skipped)
            #expect(error.localizedMessage?.key == .operation_same_folder)
        }
        #expect(FileManager.default.fileExists(atPath: nested.path))
    }

    @Test func aNameWin32CannotWriteMovesThroughItsHandle() async throws {
        let root = try fixture(); defer { remove(root) }
        let destination = try folder(root, "destination")
        // A trailing dot: a plain Win32 path would strip it and reach
        // another item. Handle-relative actions keep the exact name.
        let odd = extended(root.appendingPathComponent("odd."))
        try createExtended(odd)
        let scan = try await Scan(root)
        let target = try await scan.prepared("odd.")
        #expect(target.win32Path == nil)
        #expect(await key(of: { try await run(.trash, target) }) == .operation_invalid_name)
        try await run(.move, target, destination: destination)
        let moved = extended(destination.appendingPathComponent("odd."))
        #expect(attributesExist(moved))
        #expect(!attributesExist(odd))
        _ = moved.withWide { DeleteFileW($0) }
    }

    /// A name of one UTF-16 unit, the shortest rename request, moves as a
    /// file and as a folder.
    @Test(arguments: [false, true])
    func aOneUnitNameMoves(directory: Bool) async throws {
        let root = try fixture(); defer { remove(root) }
        let destination = try folder(root, "destination")
        let source = directory ? try folder(root, "a") : root.appendingPathComponent("a")
        try write(directory ? source.appendingPathComponent("inner.txt") : source)
        try await run(.move, try await Scan(root).prepared("a"), destination: destination)
        let moved = destination.appendingPathComponent("a")
        #expect(try read(directory ? moved.appendingPathComponent("inner.txt") : moved) == "original")
        #expect(try names(root) == ["destination"])
    }

    /// A Replace of a one-unit name: a failed commit renames the original
    /// back under that name, and a later one replaces it.
    @Test func aOneUnitReplacementRollsBackAndCommits() async throws {
        let root = try fixture(); defer { remove(root) }
        let destination = try folder(root, "destination")
        let source = root.appendingPathComponent("a"), existing = destination.appendingPathComponent("a")
        try write(source); try write(existing, "existing")
        let target = try await Scan(root).prepared("a")
        let error = await run(.move, target, destination: destination, decide: { _, _, _, _ in .replace }) { step in
            if step == .commit { throw WindowsSystemError(code: DWORD(ERROR_DISK_FULL)) }
        }
        #expect((error as? GatheredActionError)?.partial == false)
        #expect(try names(destination) == ["a"])
        #expect(try read(existing) == "existing")
        #expect(try read(source) == "original")
        try await run(.move, target, destination: destination) { _, _, _, _ in .replace }
        #expect(try names(destination) == ["a"])
        #expect(try read(existing) == "original")
        #expect(try names(root) == ["destination"])
    }

    /// An arrival at the destination name between the replacement's rename
    /// aside and the item's rename: the arrival stays, the original stays
    /// aside, and the partial outcome names it, so the snapshot goes stale.
    @Test func anArrivalBetweenTheRenamesKeepsTheOriginalAside() async throws {
        let root = try fixture(); defer { remove(root) }
        let destination = try folder(root, "destination")
        let source = root.appendingPathComponent("file.txt"), existing = destination.appendingPathComponent("file.txt")
        try write(source); try write(existing, "existing")
        let target = try await Scan(root).prepared("file.txt")
        let outcomes = await WindowsGatheredActions.$stagedMoveBarrier.withValue({ step in
            if step == .commit { try Data("new arrival".utf8).write(to: existing) }
        }) {
            await GatheredOperationCoordinator.run([GatheredOperationInput(id: NodeID(rawValue: 1), perform: {
                try await run(.move, target, destination: destination) { _, _, _, _ in .replace }
            })]) { _ in }
        }
        let outcome = try #require(outcomes.first)
        #expect(outcome.result == .partial)
        #expect(outcome.mutated)
        let aside = try #require(try names(destination).first { $0.hasPrefix(".diskit-replaced-") })
        #expect(outcome.message.contains(aside))
        #expect(try names(destination) == [aside, "file.txt"])
        #expect(try read(existing) == "new arrival")
        #expect(try read(destination.appendingPathComponent(aside)) == "existing")
        #expect(try read(source) == "original")
    }

    /// A restoration the system denies after a failed commit: the partial
    /// outcome keeps both errors and names the original's place aside.
    @Test func aDeniedRestorationKeepsBothErrors() async throws {
        let root = try fixture(); defer { remove(root) }
        let destination = try folder(root, "destination")
        let source = root.appendingPathComponent("file.txt"), existing = destination.appendingPathComponent("file.txt")
        try write(source); try write(existing, "existing")
        let target = try await Scan(root).prepared("file.txt")
        let commit = WindowsSystemError(code: DWORD(ERROR_DISK_FULL))
        let restore = WindowsSystemError(code: DWORD(ERROR_ACCESS_DENIED))
        let error = await run(.move, target, destination: destination, decide: { _, _, _, _ in .replace }) { step in
            if step == .commit { throw commit }
            if step == .restore { throw restore }
        }
        let failure = try #require(error as? GatheredActionError)
        #expect(failure.partial)
        #expect(failure.description.contains(commit.text))
        #expect(failure.description.contains(restore.text))
        let aside = try #require(try names(destination).first { $0.hasPrefix(".diskit-replaced-") })
        #expect(failure.description.contains(aside))
        #expect(try names(destination) == [aside])
        #expect(try read(destination.appendingPathComponent(aside)) == "existing")
        #expect(try read(source) == "original")
    }

    // MARK: Delete

    @Test func deleteNeedsADecisionAndRevalidatesAfterThePrompt() async throws {
        let root = try fixture(); defer { remove(root) }
        let kept = root.appendingPathComponent("kept.txt")
        let changed = root.appendingPathComponent("changed.txt")
        try write(kept); try write(changed)
        let scan = try await Scan(root)
        let target = try await scan.prepared("kept.txt")
        do {
            try await run(.delete, target) { kind, _, directory, allowed in
                #expect(kind == .delete); #expect(!directory); #expect(!allowed)
                #expect(FileManager.default.fileExists(atPath: kept.path))
                return .skip
            }
            Issue.record("skip must remain distinct")
        } catch let error as GatheredActionError { #expect(error.skipped) }
        await #expect(throws: CancellationError.self) {
            try await run(.delete, target) { _, _, _, _ in .cancel }
        }
        #expect(FileManager.default.fileExists(atPath: kept.path))

        let other = try await scan.prepared("changed.txt")
        await #expect(throws: (any Error).self) {
            try await run(.delete, other) { _, _, _, _ in
                try Data("replacement with different contents".utf8).write(to: changed)
                return .delete
            }
        }
        #expect(try read(changed) == "replacement with different contents")

        try await run(.delete, target) { _, _, _, _ in .delete }
        #expect(!FileManager.default.fileExists(atPath: kept.path))
    }

    @Test func aFolderDeleteRemovesLinksNotTheirTargets() async throws {
        let root = try fixture(); defer { remove(root) }
        let outside = try fixture(); defer { remove(outside) }
        try write(outside.appendingPathComponent("keep.txt"))
        let tree = try folder(root, "tree")
        let readOnly = try folder(tree, "nested").appendingPathComponent("deep.txt")
        try write(readOnly)
        #expect(readOnly.path.withWide { SetFileAttributesW($0, DWORD(FILE_ATTRIBUTE_READONLY)) })
        try WindowsTestJunction.set(on: try folder(tree, "link"), target: outside)
        let scan = try await Scan(root)
        let target = try await scan.prepared("tree")
        try await run(.delete, target) { _, _, directory, _ in
            #expect(directory)
            return .delete
        }
        #expect(!FileManager.default.fileExists(atPath: tree.path))
        #expect(try read(outside.appendingPathComponent("keep.txt")) == "original")
    }

    /// A volume refusing POSIX disposition, or every extended disposition:
    /// a read-only file, and a folder with a read-only folder and file
    /// inside, are still deleted.
    @Test(arguments: [false, true])
    func readOnlyItemsAreDeletedWithoutTheExtendedDisposition(refusingAll: Bool) async throws {
        let root = try fixture(); defer { remove(root) }
        let file = root.appendingPathComponent("locked.txt")
        let nested = try folder(try folder(root, "tree"), "nested")
        let deep = nested.appendingPathComponent("deep.txt")
        try write(file); try write(deep)
        for url in [file, deep, nested] {
            #expect(url.path.withWide { SetFileAttributesW($0, DWORD(FILE_ATTRIBUTE_READONLY)) })
        }
        let scan = try await Scan(root)
        let targets = [try await scan.prepared("locked.txt"), try await scan.prepared("tree")]
        let posix: DWORD = 0x2
        try await WindowsGatheredActions.$dispositionFault.withValue({ flags in
            refusingAll || flags & posix != 0 ? DWORD(ERROR_INVALID_PARAMETER) : nil
        }) {
            for target in targets { try await run(.delete, target) { _, _, _, _ in .delete } }
        }
        #expect(try names(root) == [])
    }

    /// Where only the legacy disposition remains and it still fails, a
    /// read-only object gets its attribute back.
    @Test func aFailedFallbackRestoresTheReadOnlyAttribute() throws {
        let root = try fixture(); defer { remove(root) }
        let kept = try folder(root, "kept")
        try write(kept.appendingPathComponent("inner.txt"))
        #expect(kept.path.withWide { SetFileAttributesW($0, DWORD(FILE_ATTRIBUTE_READONLY)) })
        defer { _ = kept.path.withWide { SetFileAttributesW($0, DWORD(FILE_ATTRIBUTE_NORMAL)) } }
        let handle = kept.path.withWide {
            CreateFileW($0, DWORD(DELETE) | DWORD(FILE_READ_ATTRIBUTES),
                        DWORD(FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE), nil,
                        DWORD(OPEN_EXISTING), DWORD(FILE_FLAG_BACKUP_SEMANTICS), nil)
        }
        guard handle != INVALID_HANDLE_VALUE, let handle else { throw CocoaError(.fileReadUnknown) }
        defer { CloseHandle(handle) }
        #expect(throws: WindowsSystemError(code: DWORD(ERROR_DIR_NOT_EMPTY))) {
            try WindowsGatheredActions.$dispositionFault.withValue({ _ in DWORD(ERROR_NOT_SUPPORTED) }) {
                try WindowsMetadataAdapter().dispose(handle)
            }
        }
        #expect(kept.path.withWide { GetFileAttributesW($0) } & DWORD(FILE_ATTRIBUTE_READONLY) != 0)
        #expect(try names(kept) == ["inner.txt"])
    }

    @Test func cancellationDuringTheFinalRevalidationNeverDeletes() async throws {
        let root = try fixture(); defer { remove(root) }
        let source = root.appendingPathComponent("cancel.bin")
        try write(source)
        let scan = try await Scan(root)
        let target = try await scan.prepared("cancel.bin")
        let task = Task {
            try await run(.delete, target, boundary: Boundary { _ in
                withUnsafeCurrentTask { $0?.cancel() }
            }) { _, _, _, _ in .delete }
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(FileManager.default.fileExists(atPath: source.path))
    }

    @Test func cancellingAFolderDeleteStopsAfterTheFirstChild() async throws {
        let root = try fixture(); defer { remove(root) }
        let tree = try folder(root, "tree")
        for name in ["a.txt", "b.txt", "c.txt"] { try write(tree.appendingPathComponent(name)) }
        let target = try await Scan(root).prepared("tree")
        let error = await Task {
            await run(.delete, target, decide: { _, _, _, _ in .delete }) { step in
                if case .deleted = step { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }.value
        let failure = try #require(error as? GatheredActionError)
        #expect(failure.partial)
        #expect(failure.localizedMessage?.key == .operation_delete_failed)
        #expect(try names(tree) == ["b.txt", "c.txt"])
    }

    /// A folder too wide for one listing call is listed through one buffer,
    /// and every call's names reach their own children.
    @Test func aWideFolderDeleteListsEachFolderThroughOneBuffer() async throws {
        let root = try fixture(); defer { remove(root) }
        let tree = try folder(root, "tree")
        let padding = String(repeating: "listing-", count: 8)
        var expected: Set<String> = ["nested", "inner.txt"]
        for index in 0 ..< 1_000 {
            let name = String(format: "entry-%04d-", index) + padding +
                (index.isMultiple(of: 7) ? "h\u{E9}llo-\u{65E5}\u{672C}.bin" : ".bin")
            try write(tree.appendingPathComponent(name))
            expected.insert(name)
        }
        try write(try folder(tree, "nested").appendingPathComponent("inner.txt"))
        let target = try await Scan(root).prepared("tree")
        let tally = ListingTally()
        let error = await WindowsGatheredActions.$listingBufferMade.withValue({ tally.buffer() }) {
            await run(.delete, target, decide: { _, _, _, _ in .delete }) { step in
                if case .deleted(let name) = step { tally.deleted(String(decoding: name, as: UTF16.self)) }
            }
        }
        #expect(error == nil)
        #expect(!FileManager.default.fileExists(atPath: tree.path))
        let (buffers, deleted) = tally.counts
        // `tree` and `nested`, though `tree`'s names fill more than one call.
        #expect(buffers == 2)
        #expect(deleted.count == expected.count)
        #expect(Set(deleted) == expected)
    }

    // MARK: Recycle Bin

    @Test func aRecycleBinRefusalNeverDeletes() async throws {
        let root = try fixture(); defer { remove(root) }
        let source = root.appendingPathComponent("large.bin")
        try write(source)
        let scan = try await Scan(root)
        let target = try await scan.prepared("large.bin")
        for (result, expected) in [(DU_RECYCLE_REFUSED, ProductMessageKey.operation_recycle_unavailable),
                                   (DU_RECYCLE_CHANGED, .operation_changed),
                                   (DU_RECYCLE_FAILED, .operation_recycle_failed)] {
            #expect(await key(of: {
                try await WindowsGatheredActions.perform(
                    action: .trash, target: target, destination: nil, revalidate: {},
                    decide: { _, _, _, _ in .cancel },
                    recycle: { _, _, _ in (Int32(result), Int32(bitPattern: 0x8000_4005)) })
            }) == expected)
            #expect(try read(source) == "original")
        }
    }

    @Test func theShellRefusesAnItemThatIsNotTheExpectedObject() throws {
        let root = try fixture(); defer { remove(root) }
        let source = root.appendingPathComponent("other.bin")
        try write(source)
        let identity = try fileID(source)
        var cancel: CLong = 0, hresult: CLong = 0
        // The Shell refuses `URL.path`'s forward slashes before any check.
        let result = plain(extended(source)).withWide {
            du_windows_recycle($0, 0, identity.volumeSerialNumber, identity.fileIDHigh,
                               identity.fileIDLow &+ 1, &cancel, &hresult)
        }
        #expect(Int(result) == Int(DU_RECYCLE_CHANGED))
        #expect(try read(source) == "original")
    }

    /// A check that can't complete as the Shell takes the item is a recycle
    /// failure with its cause, not a changed item, and the item stays: a
    /// failed display-name query, a denied open, a failed identity query.
    @Test(arguments: [DU_RECYCLE_FAULT_DISPLAY_NAME, DU_RECYCLE_FAULT_OPEN, DU_RECYCLE_FAULT_QUERY])
    func aCheckThatCannotCompleteIsAFailureWithItsCause(fault: Int) async throws {
        let root = try fixture(); defer { remove(root) }
        let source = root.appendingPathComponent("checked.bin")
        try write(source)
        let target = try await Scan(root).prepared("checked.bin")
        let error = DWORD(fault == DU_RECYCLE_FAULT_QUERY ? ERROR_INVALID_PARAMETER : ERROR_ACCESS_DENIED)
        do {
            try await WindowsGatheredActions.perform(
                action: .trash, target: target, destination: nil, revalidate: {},
                decide: { _, _, _, _ in .cancel },
                recycle: { path, target, cancel in
                    var hresult: CLong = 0
                    let identity = target.identity.state.identity
                    let result = path.withWide {
                        du_windows_recycle_fault($0, 0, identity.volumeSerialNumber, identity.fileIDHigh,
                                                 identity.fileIDLow, cancel, &hresult, Int32(fault), error)
                    }
                    return (result, Int32(hresult))
                })
            Issue.record("the recycle must fail")
        } catch let failure as GatheredActionError {
            #expect(failure.localizedMessage?.key == .operation_recycle_failed)
            #expect(failure.description.contains(WindowsSystemError(code: error).text))
        }
        #expect(try read(source) == "original")
    }

    /// A Shell item that can't be made from the path is a failure with its
    /// cause; for a path with nothing there, the item changed.
    @Test func aShellItemThatCannotBeMadeIsAFailureUnlessTheItemIsGone() throws {
        let root = try fixture(); defer { remove(root) }
        let source = root.appendingPathComponent("unparsed.bin")
        try write(source)
        let identity = try fileID(source)
        var cancel: CLong = 0, hresult: CLong = 0
        // The Shell refuses `URL.path`'s forward slashes.
        var result = source.path.withWide {
            du_windows_recycle($0, 0, identity.volumeSerialNumber, identity.fileIDHigh,
                               identity.fileIDLow, &cancel, &hresult)
        }
        #expect(Int(result) == Int(DU_RECYCLE_FAILED))
        #expect(hresult < 0)
        #expect(try read(source) == "original")
        hresult = 0
        result = plain(extended(root.appendingPathComponent("missing.bin"))).withWide {
            du_windows_recycle($0, 0, identity.volumeSerialNumber, identity.fileIDHigh,
                               identity.fileIDLow, &cancel, &hresult)
        }
        #expect(Int(result) == Int(DU_RECYCLE_CHANGED))
    }

    @Test func aCancelledRecycleRemovesNothing() async throws {
        let root = try fixture(); defer { remove(root) }
        let source = root.appendingPathComponent("cancelled.bin")
        try write(source)
        // The Shell stops at a set flag before it checks the item, whose
        // wrong identity keeps it even if the flag goes unread.
        let identity = try fileID(source)
        var cancel: CLong = 1, hresult: CLong = 0
        let result = plain(extended(source)).withWide {
            du_windows_recycle($0, 0, identity.volumeSerialNumber, identity.fileIDHigh,
                               identity.fileIDLow &+ 1, &cancel, &hresult)
        }
        #expect(Int(result) == Int(DU_RECYCLE_CANCELLED))
        #expect(try read(source) == "original")

        // Cancelling the task while the Shell runs sets that flag.
        let target = try await Scan(root).prepared("cancelled.bin")
        let task = Task {
            try await WindowsGatheredActions.perform(
                action: .trash, target: target, destination: nil, revalidate: {},
                decide: { _, _, _, _ in .cancel },
                recycle: { _, _, cancel in
                    withUnsafeCurrentTask { $0?.cancel() }
                    return (Int32(cancel.pointee != 0 ? DU_RECYCLE_CANCELLED : DU_RECYCLE_DONE), 0)
                })
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(try read(source) == "original")
    }

    @Test(arguments: [false, true])
    func theShellRecyclesAFixtureItem(directory: Bool) async throws {
        let root = try fixture(); defer { remove(root) }
        let source = directory ? try folder(root, "recycled") : root.appendingPathComponent("recycled.txt")
        try write(directory ? source.appendingPathComponent("inner.txt") : source)
        let scan = try await Scan(root)
        let target = try await scan.prepared(directory ? "recycled" : "recycled.txt")
        // Followed into the Recycle Bin by handle, so the test removes only
        // its own item there.
        let follower = try openAttributes(source)
        defer { CloseHandle(follower) }
        try await run(.trash, target)
        #expect(!FileManager.default.fileExists(atPath: source.path))
        let recycled = try finalPath(follower)
        #expect(recycled.localizedCaseInsensitiveContains("$Recycle.Bin"))
        let separator = try #require(recycled.lastIndex(of: "\\"))
        let leaf = recycled[recycled.index(after: separator)...]
        try #require(leaf.hasPrefix("$R"))
        let information = recycled[..<separator] + "\\$I" + leaf.dropFirst(2)
        try? FileManager.default.removeItem(atPath: plain(recycled))
        try? FileManager.default.removeItem(atPath: plain(String(information)))
    }

    // MARK: Cross-volume Move

    @Test(.enabled(if: crossVolumeRoot != nil))
    func aCrossVolumeMoveStagesThenRemovesTheSource() async throws {
        let root = try fixture(); defer { remove(root) }
        let destination = try crossVolumeFixture(); defer { remove(destination) }
        try write(root.appendingPathComponent("file.txt"))
        let tree = try folder(root, "tree")
        try write(try folder(tree, "nested").appendingPathComponent("deep.txt"))
        let scan = try await Scan(root)
        try await run(.move, try await scan.prepared("file.txt"), destination: destination)
        try await run(.move, try await scan.prepared("tree"), destination: destination)
        #expect(try names(destination) == ["file.txt", "tree"])
        #expect(try read(destination.appendingPathComponent("tree/nested/deep.txt")) == "original")
        #expect(try names(root) == [])
    }

    /// A one-unit name as the staged item's final rename.
    @Test(.enabled(if: crossVolumeRoot != nil), arguments: [false, true])
    func aOneUnitNameMovesThroughAStage(directory: Bool) async throws {
        let root = try fixture(); defer { remove(root) }
        let destination = try crossVolumeFixture(); defer { remove(destination) }
        let source = directory ? try folder(root, "a") : root.appendingPathComponent("a")
        try write(directory ? source.appendingPathComponent("inner.txt") : source)
        try await run(.move, try await Scan(root).prepared("a"), destination: destination)
        let moved = destination.appendingPathComponent("a")
        #expect(try read(directory ? moved.appendingPathComponent("inner.txt") : moved) == "original")
        #expect(try names(destination) == ["a"])
        #expect(try names(root) == [])
    }

    @Test(.enabled(if: crossVolumeRoot != nil), arguments: [3, 4])
    func aDeepChangeDuringAStagedMoveKeepsTheSource(changeAt: Int) async throws {
        let root = try fixture(); defer { remove(root) }
        let destination = try crossVolumeFixture(); defer { remove(destination) }
        let tree = try folder(root, "tree")
        let deep = try folder(tree, "nested").appendingPathComponent("deep.txt")
        try write(deep)
        let scan = try await Scan(root)
        let target = try await scan.prepared("tree")
        // Revalidation runs on entry, after the prompts, after the copy and
        // after the commit.
        let boundary = Boundary { count in
            if count == changeAt { try Data("original changed".utf8).write(to: deep) }
        }
        do {
            try await run(.move, target, destination: destination, boundary: boundary)
            Issue.record("a changed tree must keep its source")
        } catch let error as GatheredActionError {
            #expect(error.partial == (changeAt == 4))
        }
        #expect(try read(deep) == "original changed")
        #expect(try names(destination) == (changeAt == 4 ? ["tree"] : []))
    }

    // MARK: Staged Move source binding

    // Each case changes the source at a staged Move step. A change the
    // system allows must survive the Move, which then reports a partial
    // outcome; one it refuses leaves nothing to keep.

    @Test(.enabled(if: crossVolumeRoot != nil))
    func aChangeAfterTheFinalComparisonIsKept() async throws {
        let root = try fixture(); defer { remove(root) }
        let destination = try crossVolumeFixture(); defer { remove(destination) }
        let tree = try folder(root, "tree")
        let nested = try folder(tree, "nested")
        let deep = nested.appendingPathComponent("deep.txt")
        try write(deep)
        let target = try await Scan(root).prepared("tree")
        let changes = SourceChanges()
        let error = await run(.move, target, destination: destination) { step in
            guard case .removal = step else { return }
            changes.once {
                changes.write(tree.appendingPathComponent("arrival.txt"), "arrival")
                changes.move(deep, to: nested.appendingPathComponent("aside.txt"))
                changes.write(deep, "replacement")
            }
        }
        expectKept(changes, error)
        #expect(try read(destination.appendingPathComponent("tree/nested/deep.txt")) == "original")
    }

    @Test(.enabled(if: crossVolumeRoot != nil))
    func aWriteBetweenChildRemovalsIsKept() async throws {
        let root = try fixture(); defer { remove(root) }
        let destination = try crossVolumeFixture(); defer { remove(destination) }
        let tree = try folder(root, "tree")
        try write(tree.appendingPathComponent("a.txt"))
        let later = tree.appendingPathComponent("b.txt")
        try write(later)
        let target = try await Scan(root).prepared("tree")
        let changes = SourceChanges()
        // b.txt is removed after a.txt.
        let error = await run(.move, target, destination: destination) { step in
            if step == .removal(Array("b.txt".utf16)) { changes.write(later, "written") }
        }
        expectKept(changes, error)
        #expect(try read(destination.appendingPathComponent("tree/a.txt")) == "original")
        #expect(try read(destination.appendingPathComponent("tree/b.txt")) == "original")
    }

    @Test(.enabled(if: crossVolumeRoot != nil))
    func aFileWrittenBeforeItsRemovalIsKept() async throws {
        let root = try fixture(); defer { remove(root) }
        let destination = try crossVolumeFixture(); defer { remove(destination) }
        let source = root.appendingPathComponent("file.txt")
        try write(source)
        let target = try await Scan(root).prepared("file.txt")
        let changes = SourceChanges()
        let error = await run(.move, target, destination: destination) { step in
            if step == .removal([]) { changes.write(source, "written") }
        }
        expectKept(changes, error)
        #expect(try read(destination.appendingPathComponent("file.txt")) == "original")
    }

    /// A file link planted during the copy at the source's own name or at a
    /// child's name. Its target is open sharing nothing, so following it
    /// would fail the copy instead of refusing the commit.
    @Test(.enabled(if: crossVolumeRoot != nil && fileLinksAvailable), arguments: [false, true])
    func aFileLinkPlantedDuringTheCopyIsNeverFollowed(inFolder: Bool) async throws {
        let root = try fixture(); defer { remove(root) }
        let outside = try fixture(); defer { remove(outside) }
        let destination = try crossVolumeFixture(); defer { remove(destination) }
        let secret = outside.appendingPathComponent("secret.txt")
        try write(secret, "outside")
        let parent = inFolder ? try folder(root, "tree") : root
        let linked = parent.appendingPathComponent("a.txt")
        let real = parent.appendingPathComponent("a-real.txt")
        try write(linked)
        let target = try await Scan(root).prepared(inFolder ? "tree" : "a.txt")
        let exclusive = try openExclusively(secret); defer { CloseHandle(exclusive) }
        let planted = SourceChanges()
        let error = await run(.move, target, destination: destination) { step in
            guard step == .copy(inFolder ? Array("a.txt".utf16) : []) else { return }
            planted.once {
                if (try? FileManager.default.moveItem(at: linked, to: real)) != nil, fileLink(linked, to: secret) {
                    planted.mark()
                }
            }
        }
        #expect(planted.marked)
        #expect((error as? GatheredActionError)?.localizedMessage?.key == .operation_changed)
        #expect(try names(destination) == [])
        #expect(try read(real) == "original")
    }

    /// An intermediate folder replaced during the copy by a junction to a
    /// folder outside, whose same-named file is open sharing nothing.
    @Test(.enabled(if: crossVolumeRoot != nil))
    func anIntermediateFolderSubstitutedDuringTheCopyIsNeverFollowed() async throws {
        let root = try fixture(); defer { remove(root) }
        let outside = try fixture(); defer { remove(outside) }
        let destination = try crossVolumeFixture(); defer { remove(destination) }
        try write(outside.appendingPathComponent("deep.txt"), "outside")
        let tree = try folder(root, "tree")
        let nested = try folder(tree, "nested")
        try write(nested.appendingPathComponent("deep.txt"))
        let real = tree.appendingPathComponent("nested-real")
        let target = try await Scan(root).prepared("tree")
        let exclusive = try openExclusively(outside.appendingPathComponent("deep.txt"))
        defer { CloseHandle(exclusive) }
        let planted = SourceChanges()
        let error = await run(.move, target, destination: destination) { step in
            guard step == .copy(Array("nested\\deep.txt".utf16)) else { return }
            // Holding the folder's entries open can refuse the rename; then
            // nothing was substituted and the Move completes.
            guard (try? FileManager.default.moveItem(at: nested, to: real)) != nil else { return }
            if (try? FileManager.default.createDirectory(at: nested, withIntermediateDirectories: false)) != nil,
               (try? WindowsTestJunction.set(on: nested, target: outside)) != nil {
                planted.mark()
            }
        }
        if planted.marked {
            #expect((error as? GatheredActionError)?.localizedMessage?.key == .operation_changed)
            #expect(try names(destination) == [])
            #expect(try read(real.appendingPathComponent("deep.txt")) == "original")
        } else {
            #expect(error == nil)
            #expect(try read(destination.appendingPathComponent("tree/nested/deep.txt")) == "original")
        }
    }

    // MARK: Staged Move directory streams

    /// A named data stream on the moved folder itself or on a folder inside
    /// it reaches the destination, and the source goes.
    @Test(.enabled(if: crossVolumeRoot != nil), arguments: [false, true])
    func aCrossVolumeFolderMoveKeepsDirectoryStreams(nested: Bool) async throws {
        let root = try fixture(); defer { remove(root) }
        let destination = try crossVolumeFixture(); defer { remove(destination) }
        let tree = try folder(root, "tree")
        let inner = try folder(tree, "nested")
        try write(inner.appendingPathComponent("deep.txt"))
        try writeStream(nested ? inner : tree, "note", "folder note")
        try await run(.move, try await Scan(root).prepared("tree"), destination: destination)
        let moved = destination.appendingPathComponent("tree", isDirectory: true)
        #expect(readStream(nested ? moved.appendingPathComponent("nested", isDirectory: true) : moved, "note")
            == "folder note")
        #expect(try read(moved.appendingPathComponent("nested/deep.txt")) == "original")
        #expect(try names(root) == [])
    }

    /// A folder's stream rewritten after capture, just before that folder is
    /// copied, refuses the commit and keeps the source as changed.
    @Test(.enabled(if: crossVolumeRoot != nil), arguments: [false, true])
    func aDirectoryStreamChangedAfterCaptureKeepsTheSource(nested: Bool) async throws {
        let root = try fixture(); defer { remove(root) }
        let destination = try crossVolumeFixture(); defer { remove(destination) }
        let tree = try folder(root, "tree")
        let inner = try folder(tree, "nested")
        let changed = nested ? inner : tree
        try writeStream(changed, "note", "folder note")
        let target = try await Scan(root).prepared("tree")
        let rewritten = SourceChanges()
        let error = await run(.move, target, destination: destination) { step in
            guard step == .copy(nested ? Array("nested".utf16) : []) else { return }
            rewritten.once {
                if (try? writeStream(changed, "note", "folder note, rewritten")) != nil { rewritten.mark() }
            }
        }
        #expect(rewritten.marked)
        #expect((error as? GatheredActionError)?.localizedMessage?.key == .operation_changed)
        #expect(try names(destination) == [])
        #expect(readStream(changed, "note") == "folder note, rewritten")
        #expect(try names(tree) == ["nested"])
    }

    // MARK: Staged Move to a volume without named streams

    /// The metadata streams [MS-FSCC] 5.6 names that Windows itself
    /// writes are dropped, by name without ASCII case; any other is not.
    @Test func onlyWindowsMetadataStreamsAreDroppable() {
        for name in [":Zone.Identifier:$DATA", ":ZONE.IDENTIFIER:$data", ":encryptable:$DATA", ":favicon:$DATA"] {
            #expect(WindowsMetadataStream.isDroppable(Array(name.utf16)), "\(name)")
        }
        for name in ["", "Zone.Identifier", ":Zone.Identifier", ":Zone.Identifier.bak:$DATA", ":note:$DATA",
                     ":\u{2663}SummaryInformation:$DATA", ":AFP_AfpInfo:$DATA", ":AFP_Resource:$DATA",
                     ":WofCompressedData:$DATA", ":OECustomProperty:$DATA", ":SmartScreen:$DATA"] {
            #expect(!WindowsMetadataStream.isDroppable(Array(name.utf16)), "\(name)")
        }
    }

    /// A downloaded file, alone or in a folder, moves to a FAT32 or
    /// exFAT volume without its `Zone.Identifier` stream, and the source goes.
    @Test(.enabled(if: fatVolumeRoot != nil), arguments: [false, true])
    func aMoveToAVolumeWithoutStreamsDropsMetadataStreams(directory: Bool) async throws {
        let root = try fixture(); defer { remove(root) }
        let destination = try fatFixture(); defer { remove(destination) }
        let parent = directory ? try folder(root, "tree") : root
        let file = parent.appendingPathComponent("download.txt")
        try write(file)
        try writeStream(file, "Zone.Identifier", "[ZoneTransfer]\r\nZoneId=3\r\n")
        try await run(.move, try await Scan(root).prepared(directory ? "tree" : "download.txt"), destination: destination)
        let moved = destination.appendingPathComponent(directory ? "tree/download.txt" : "download.txt")
        #expect(try read(moved) == "original")
        #expect(readStream(moved, "Zone.Identifier") == nil)
        #expect(try names(destination) == [directory ? "tree" : "download.txt"])
        #expect(try names(root) == [])
    }

    /// Any other stream, with or without a metadata stream beside
    /// it, still refuses the Move there, keeping the source and its streams.
    @Test(.enabled(if: fatVolumeRoot != nil), arguments: [false, true])
    func aMoveToAVolumeWithoutStreamsRefusesOtherStreams(withMetadata: Bool) async throws {
        let root = try fixture(); defer { remove(root) }
        let destination = try fatFixture(); defer { remove(destination) }
        let file = root.appendingPathComponent("noted.txt")
        try write(file)
        try writeStream(file, "note", "kept")
        if withMetadata { try writeStream(file, "Zone.Identifier", "[ZoneTransfer]\r\nZoneId=3\r\n") }
        let target = try await Scan(root).prepared("noted.txt")
        #expect(await key(of: { try await run(.move, target, destination: destination) }) == .operation_move_item)
        #expect(try names(destination) == [])
        #expect(try read(file) == "original")
        #expect(readStream(file, "note") == "kept")
    }

    // MARK: Staged Move cancellation and cleanup

    /// Cancelled once the stage holds data, the copy stops a chunk later,
    /// long before the end, and the stage goes.
    @Test(.enabled(if: crossVolumeRoot != nil))
    func cancellingDuringALargeCopyStopsItAndRemovesTheStage() async throws {
        let root = try fixture(); defer { remove(root) }
        let destination = try crossVolumeFixture(); defer { remove(destination) }
        let source = root.appendingPathComponent("large.bin")
        let size = 256 * 1_024 * 1_024
        try Data(repeating: 0x5a, count: size).write(to: source)
        let target = try await Scan(root).prepared("large.bin")
        let task = Task { try await run(.move, target, destination: destination) }
        let watch = StageWatch(destination) { task.cancel() }
        await #expect(throws: CancellationError.self) { try await task.value }
        watch.stop()
        #expect(watch.fired)
        #expect(watch.largest < Int64(size / 2))
        #expect(try names(destination) == [])
        #expect((try FileManager.default.attributesOfItem(atPath: source.path)[.size] as? NSNumber)?.intValue
            == size)
    }

    /// A staged child the cleanup after a failed copy cannot remove: the
    /// rest of the stage still goes, and the outcome names the stage and
    /// keeps the copy's error.
    @Test(.enabled(if: crossVolumeRoot != nil))
    func aStagedChildTheCleanupCannotRemoveIsReported() async throws {
        let root = try fixture(); defer { remove(root) }
        let destination = try crossVolumeFixture(); defer { remove(destination) }
        let tree = try folder(root, "tree")
        for name in ["a.txt", "b.txt", "c.txt"] { try write(tree.appendingPathComponent(name)) }
        let target = try await Scan(root).prepared("tree")
        let held = HeldHandles(); defer { held.close() }
        let copyError = WindowsSystemError(code: DWORD(ERROR_DISK_FULL))
        let error = await run(.move, target, destination: destination) { step in
            // a.txt and b.txt are staged; a.txt stays open, sharing nothing.
            guard step == .copy(Array("c.txt".utf16)), let stage = stagedFolder(in: destination) else { return }
            held.add(try openExclusively(stage.appendingPathComponent("item/a.txt")))
            throw copyError
        }
        let failure = try #require(error as? GatheredActionError)
        #expect(failure.partial)
        let stage = try #require(stagedFolder(in: destination))
        #expect(failure.description.contains(stage.lastPathComponent))
        #expect(failure.description.contains(copyError.text))
        #expect(try names(stage) == ["item"])
        #expect(try names(stage.appendingPathComponent("item")) == ["a.txt"])
        #expect(try names(tree) == ["a.txt", "b.txt", "c.txt"])
    }

    /// A stage the cleanup cannot remove after a complete Move, as an entry
    /// in it is held: the outcome is partial and names the stage.
    @Test(.enabled(if: crossVolumeRoot != nil))
    func aStageThatSurvivesACompleteMoveIsReported() async throws {
        let root = try fixture(); defer { remove(root) }
        let destination = try crossVolumeFixture(); defer { remove(destination) }
        let source = root.appendingPathComponent("file.txt")
        try write(source)
        let target = try await Scan(root).prepared("file.txt")
        let held = HeldHandles(); defer { held.close() }
        let error = await run(.move, target, destination: destination) { step in
            guard step == .removal([]), let stage = stagedFolder(in: destination) else { return }
            let stray = stage.appendingPathComponent("stray.txt")
            try write(stray)
            held.add(try openExclusively(stray))
        }
        let failure = try #require(error as? GatheredActionError)
        #expect(failure.partial)
        let stage = try #require(stagedFolder(in: destination))
        #expect(failure.description.contains(stage.lastPathComponent))
        #expect(try read(destination.appendingPathComponent("file.txt")) == "original")
        #expect(!FileManager.default.fileExists(atPath: source.path))
    }

    // MARK: Helpers

    private static var crossVolumeRoot: String? {
        ProcessInfo.processInfo.environment["DISKIT_TEST_CROSS_VOLUME_ROOT"]
    }

    /// A writable folder on a FAT32 or exFAT volume, which holds no named
    /// streams; opt-in, as such a volume is machine-specific.
    private static var fatVolumeRoot: String? {
        ProcessInfo.processInfo.environment["DISKIT_TEST_FAT_VOLUME_ROOT"]
    }

    private func fatFixture() throws -> URL {
        let base = URL(fileURLWithPath: try #require(Self.fatVolumeRoot), isDirectory: true)
        let url = base.appendingPathComponent("diskit-gathered-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    private func crossVolumeFixture() throws -> URL {
        let base = URL(fileURLWithPath: try #require(Self.crossVolumeRoot), isDirectory: true)
        let url = base.appendingPathComponent("diskit-gathered-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    private func run(
        _ action: GatheredAction, _ target: WindowsGatheredTarget, destination: URL? = nil,
        boundary: Boundary? = nil,
        decide: @escaping WindowsGatheredActions.Decide = { _, _, _, _ in .skip }
    ) async throws {
        try await WindowsGatheredActions.perform(
            action: action, target: target,
            destination: destination.map { $0.path.replacingOccurrences(of: "/", with: "\\") },
            revalidate: { try await boundary?.validate() }, decide: decide)
    }

    /// Runs the action with `barrier` at each staged Move step; the error,
    /// or nil on success.
    private func run(
        _ action: GatheredAction, _ target: WindowsGatheredTarget, destination: URL? = nil,
        decide: @escaping WindowsGatheredActions.Decide = { _, _, _, _ in .skip },
        barrier: @escaping @Sendable (WindowsGatheredActions.StagedMoveStep) throws -> Void
    ) async -> Error? {
        await WindowsGatheredActions.$stagedMoveBarrier.withValue(barrier) {
            do {
                try await run(action, target, destination: destination, decide: decide)
                return nil
            } catch {
                return error
            }
        }
    }

    /// Every change the barrier made outlasted the Move, which reported a
    /// partial outcome for it; with no change, the Move succeeded.
    private func expectKept(_ changes: SourceChanges, _ error: Error?) {
        if changes.kept.isEmpty {
            #expect(error == nil)
        } else {
            #expect((error as? GatheredActionError)?.partial == true)
        }
        for (url, text) in changes.kept {
            #expect((try? read(url)) == text, "\(url.lastPathComponent) lost")
        }
    }

    /// Whether this host lets the test create a file symbolic link, which
    /// needs Developer Mode or the symbolic-link privilege.
    private static let fileLinksAvailable: Bool = {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("diskit-link-probe-" + UUID().uuidString, isDirectory: true)
        guard (try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: false)) != nil
        else { return false }
        defer { try? FileManager.default.removeItem(at: base) }
        let target = base.appendingPathComponent("target.txt")
        guard (try? Data().write(to: target)) != nil else { return false }
        return fileLink(base.appendingPathComponent("link.txt"), to: target)
    }()

    private func openExclusively(_ url: URL) throws -> HANDLE {
        let handle = url.path.withWide {
            CreateFileW($0, DWORD(GENERIC_READ), 0, nil, DWORD(OPEN_EXISTING), DWORD(FILE_ATTRIBUTE_NORMAL), nil)
        }
        guard handle != INVALID_HANDLE_VALUE, let handle else { throw CocoaError(.fileReadUnknown) }
        return handle
    }

    private func key(of body: () throws -> Void) -> ProductMessageKey? {
        do { try body(); return nil } catch { return (error as? GatheredActionError)?.localizedMessage?.key }
    }

    private func key(of body: () async throws -> Void) async -> ProductMessageKey? {
        do { try await body(); return nil } catch { return (error as? GatheredActionError)?.localizedMessage?.key }
    }

    private func fixture() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("diskit-gathered-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    private func remove(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
    }

    private func folder(_ parent: URL, _ name: String) throws -> URL {
        let url = parent.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    private func write(_ url: URL, _ text: String = "original") throws {
        try Data(text.utf8).write(to: url)
    }

    private func read(_ url: URL) throws -> String {
        try String(contentsOf: url, encoding: .utf8)
    }

    private func names(_ folder: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
    }

    private func extended(_ url: URL) -> String {
        "\\\\?\\" + url.path.replacingOccurrences(of: "/", with: "\\")
    }

    private func plain(_ path: String) -> String {
        path.hasPrefix("\\\\?\\") ? String(path.dropFirst(4)) : path
    }

    private func createExtended(_ path: String) throws {
        let handle = path.withWide {
            CreateFileW($0, DWORD(GENERIC_WRITE), 0, nil, DWORD(CREATE_NEW), DWORD(FILE_ATTRIBUTE_NORMAL), nil)
        }
        guard handle != INVALID_HANDLE_VALUE, let handle else { throw CocoaError(.fileWriteUnknown) }
        CloseHandle(handle)
    }

    private func attributesExist(_ path: String) -> Bool {
        path.withWide { GetFileAttributesW($0) } != INVALID_FILE_ATTRIBUTES
    }

    private func openAttributes(_ url: URL) throws -> HANDLE {
        let handle = url.path.withWide {
            CreateFileW($0, DWORD(FILE_READ_ATTRIBUTES),
                        DWORD(FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE), nil,
                        DWORD(OPEN_EXISTING), DWORD(FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT), nil)
        }
        guard handle != INVALID_HANDLE_VALUE, let handle else { throw CocoaError(.fileReadUnknown) }
        return handle
    }

    private func finalPath(_ handle: HANDLE) throws -> String {
        var buffer = [WCHAR](repeating: 0, count: 1_024)
        let length = GetFinalPathNameByHandleW(handle, &buffer, DWORD(buffer.count),
                                               DWORD(FILE_NAME_NORMALIZED | VOLUME_NAME_DOS))
        guard length > 0, Int(length) < buffer.count else { throw CocoaError(.fileReadUnknown) }
        return String(decoding: buffer.prefix(Int(length)), as: UTF16.self)
    }

    private func fileID(_ url: URL) throws -> WindowsFileIdentity {
        let handle = try openAttributes(url)
        defer { CloseHandle(handle) }
        return try WindowsMetadataAdapter().queryIdentity(handle, fileSystem: .ntfs, attribution: nil)
    }
}

/// A completed scan of a fixture, with its items' inspection targets.
private struct Scan {
    let root: URL
    let service = ScanService()
    let handle: ScanHandle

    init(_ root: URL) async throws {
        self.root = root
        handle = try await service.startScan(ScanRequest(
            root: WindowsMetadataAdapter().scanRootToken(atPath: root.path),
            progress: ProgressPolicy(emitsChangeNotices: false)
        ))
        var finished = false
        for await event in handle.events {
            if case .finished = event { finished = true; break }
            if case .failed = event { break }
        }
        try #require(finished)
    }

    func inspection(_ name: String) async throws -> InspectionTarget {
        let hierarchy = try await service.projection(HierarchyQuery(
            scan: handle.id, focusedNode: NodeID(rawValue: 0), visibleDepth: 6
        ))
        let node = try #require(hierarchy.items.first { $0.displayName == name }?.record.id)
        return try await service.inspectionTarget(scan: handle.id, node: node)
    }

    func prepared(_ name: String) async throws -> WindowsGatheredTarget {
        try WindowsGatheredActions.prepare(try await inspection(name), root: root.path)
    }
}

/// Runs `change` with the count of each revalidation.
private actor Boundary {
    let change: @Sendable (Int) throws -> Void
    var count = 0
    init(_ change: @escaping @Sendable (Int) throws -> Void) { self.change = change }
    func validate() throws {
        count += 1
        try change(count)
    }
}

private actor Prompts {
    var values: [String] = []
    func record(_ kind: GatheredPromptKind, _ name: String, _ directory: Bool, _ allowed: Bool) {
        values.append("\(kind) \(name) \(directory ? "folder" : "file") \(allowed ? "replaceable" : "kept")")
    }
}

/// What a staged Move barrier changed in the source, from inside the Move.
private final class SourceChanges: @unchecked Sendable {
    private let lock = NSLock()
    private var made: [(URL, String)] = []
    private var fired = false
    private var flag = false

    /// Each change that succeeded, with what its file must still hold.
    var kept: [(URL, String)] { lock.withLock { made } }
    var marked: Bool { lock.withLock { flag } }

    func mark() { lock.withLock { flag = true } }

    /// Runs `body` the first time only.
    func once(_ body: () -> Void) {
        guard lock.withLock({ () -> Bool in
            defer { fired = true }
            return !fired
        }) else { return }
        body()
    }

    func write(_ url: URL, _ text: String) {
        guard (try? Data(text.utf8).write(to: url)) != nil else { return }
        lock.withLock { made.append((url, text)) }
    }

    /// Moves an unchanged fixture file, which keeps its original text.
    func move(_ url: URL, to destination: URL) {
        guard (try? FileManager.default.moveItem(at: url, to: destination)) != nil else { return }
        lock.withLock { made.append((destination, "original")) }
    }
}

/// The listing buffers a gathered action made and the children it deleted.
private final class ListingTally: @unchecked Sendable {
    private let lock = NSLock()
    private var buffers = 0
    private var names: [String] = []

    var counts: (Int, [String]) { lock.withLock { (buffers, names) } }

    func buffer() { lock.withLock { buffers += 1 } }
    func deleted(_ name: String) { lock.withLock { names.append(name) } }
}

/// Handles a test holds open until it closes them.
private final class HeldHandles: @unchecked Sendable {
    private let lock = NSLock()
    private var handles: [HANDLE] = []

    func add(_ handle: HANDLE) { lock.withLock { handles.append(handle) } }

    func close() {
        for handle in lock.withLock({ handles }) { CloseHandle(handle) }
        lock.withLock { handles = [] }
    }
}

/// A Move's stage folder in `destination`; nil without one.
private func stagedFolder(in destination: URL) -> URL? {
    guard let names = try? FileManager.default.contentsOfDirectory(atPath: destination.path),
          let stage = names.first(where: { $0.hasPrefix(".diskit-move-") }) else { return nil }
    return destination.appendingPathComponent(stage, isDirectory: true)
}

/// How much of the source's data, all bytes 0x5a, the file at `path` holds,
/// in 64 KiB blocks: bisected by each block's first byte, as the copy writes
/// in order. Neither its size nor its valid data length is a measure: the
/// backup API sets both to the whole stream's with the stream's first write.
private func writtenData(_ path: String) -> Int64? {
    let handle = path.withWide {
        CreateFileW($0, DWORD(FILE_READ_DATA), DWORD(FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE),
                    nil, DWORD(OPEN_EXISTING), 0, nil)
    }
    guard handle != INVALID_HANDLE_VALUE, let handle else { return nil }
    defer { CloseHandle(handle) }
    var size = LARGE_INTEGER()
    guard GetFileSizeEx(handle, &size) else { return nil }
    let block: Int64 = 64 * 1_024
    func holdsData(_ index: Int64) -> Bool {
        var byte: UInt8 = 0, read: DWORD = 0
        var at = OVERLAPPED()
        at.Offset = DWORD(truncatingIfNeeded: index * block)
        at.OffsetHigh = DWORD(truncatingIfNeeded: (index * block) >> 32)
        return ReadFile(handle, &byte, 1, &read, &at) && read == 1 && byte == 0x5a
    }
    // Blocks below `low` hold data; blocks from `high` on do not.
    var low: Int64 = 0, high = (size.QuadPart + block - 1) / block
    while low < high {
        let middle = (low + high) / 2
        if holdsData(middle) { low = middle + 1 } else { high = middle }
    }
    return min(low * block, size.QuadPart)
}

/// Polls a Move's stage in `destination` from a thread of its own until
/// stopped: the most data the staged item held, and `started` once it first
/// holds data.
private final class StageWatch: @unchecked Sendable {
    private let lock = NSLock()
    private var running = true, seen: Int64 = 0, didStart = false

    var largest: Int64 { lock.withLock { seen } }
    var fired: Bool { lock.withLock { didStart } }

    init(_ destination: URL, started: @escaping @Sendable () -> Void) {
        Thread { [self] in
            var item: String?
            while lock.withLock({ running }) {
                item = item ?? stagedFolder(in: destination)?.appendingPathComponent("item").path
                if let item, let size = writtenData(item) {
                    let first = lock.withLock { () -> Bool in
                        seen = max(seen, size)
                        defer { didStart = didStart || size > 0 }
                        return !didStart && size > 0
                    }
                    if first { started() }
                }
                // A timed sleep can last a whole timer tick (15.6 ms).
                Sleep(0)
            }
        }.start()
    }

    func stop() { lock.withLock { running = false } }
}

/// Makes `link` a file symbolic link to `target`, without elevation where
/// Developer Mode allows it.
private func fileLink(_ link: URL, to target: URL) -> Bool {
    link.path.withWide { linkName in
        target.path.withWide { targetName in
            CreateSymbolicLinkW(linkName, targetName, DWORD(0x2)) // SYMBOLIC_LINK_FLAG_ALLOW_UNPRIVILEGED_CREATE
        }
    } != 0
}

/// `url`'s named data stream `stream`, as a path.
private func streamPath(_ url: URL, _ stream: String) -> String {
    var path = url.path
    if path.hasSuffix("/") { path.removeLast() }
    return path + ":" + stream
}

/// Writes `text` as the whole of `url`'s named stream `stream`.
private func writeStream(_ url: URL, _ stream: String, _ text: String) throws {
    let handle = streamPath(url, stream).withWide {
        CreateFileW($0, DWORD(GENERIC_WRITE), 0, nil, DWORD(CREATE_ALWAYS), DWORD(FILE_ATTRIBUTE_NORMAL), nil)
    }
    guard handle != INVALID_HANDLE_VALUE, let handle else { throw CocoaError(.fileWriteUnknown) }
    defer { CloseHandle(handle) }
    let bytes = Array(text.utf8)
    var written: DWORD = 0
    guard WriteFile(handle, bytes, DWORD(bytes.count), &written, nil), written == DWORD(bytes.count) else {
        throw CocoaError(.fileWriteUnknown)
    }
}

/// The text of `url`'s named stream `stream`; nil when there is none.
private func readStream(_ url: URL, _ stream: String) -> String? {
    let handle = streamPath(url, stream).withWide {
        CreateFileW($0, DWORD(GENERIC_READ), DWORD(FILE_SHARE_READ), nil, DWORD(OPEN_EXISTING),
                    DWORD(FILE_ATTRIBUTE_NORMAL), nil)
    }
    guard handle != INVALID_HANDLE_VALUE, let handle else { return nil }
    defer { CloseHandle(handle) }
    var buffer = [UInt8](repeating: 0, count: 4_096)
    var read: DWORD = 0
    guard ReadFile(handle, &buffer, DWORD(buffer.count), &read, nil) else { return nil }
    return String(decoding: buffer.prefix(Int(read)), as: UTF8.self)
}

private extension String {
    func withWide<Result>(_ body: (UnsafePointer<WCHAR>) throws -> Result) rethrows -> Result {
        var units = Array(utf16)
        units.append(0)
        return try units.withUnsafeBufferPointer { try body($0.baseAddress!) }
    }
}
