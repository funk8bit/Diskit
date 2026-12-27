import Darwin
import DiskitLocalization
import DiskitScanner
import Foundation
@testable import DiskitMacAdapter
import XCTest

/// Gather file operations on disposable fixtures under the temporary folder.
/// Cross-volume checks run only when `DISKIT_TEST_CROSS_VOLUME_ROOT` names a
/// writable folder on another volume.
final class MacGatheredFileOperationsTests: XCTestCase {
    // MARK: Move through a retained scan identity

    func testGatheredMoveUsesRetainedIdentity() async throws {
        let fixture = try temporaryFixture("diskit-gather-move")
        defer { try? FileManager.default.removeItem(at: fixture) }
        let scanned = fixture.appendingPathComponent("Scanned", isDirectory: true)
        let destination = fixture.appendingPathComponent("Destination", isDirectory: true)
        try FileManager.default.createDirectory(at: scanned, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let source = scanned.appendingPathComponent("move-me.txt")
        let moved = destination.appendingPathComponent("move-me.txt")
        try Data("retained identity".utf8).write(to: source)

        let (target, url) = try await preparedTarget(named: "move-me.txt", under: scanned)
        XCTAssertEqual(url.standardizedFileURL, source.standardizedFileURL)
        let execution = try await MacGatheredFileActions.prepareMove(
            url, to: destination, sourceIsDirectory: false, decide: Self.noCollision
        )
        try await target.revalidate()
        try await MacGatheredFileActions.executeMove(url, execution: execution)

        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
        XCTAssertEqual(try Data(contentsOf: moved), Data("retained identity".utf8))
    }

    func testGatheredDirectoryMovePreservesSubtree() async throws {
        let fixture = try temporaryFixture("diskit-gather-directory-move")
        defer { try? FileManager.default.removeItem(at: fixture) }
        let scanned = fixture.appendingPathComponent("Scanned", isDirectory: true)
        let folder = scanned.appendingPathComponent("Folder", isDirectory: true)
        let nested = folder.appendingPathComponent("Nested", isDirectory: true)
        let destination = fixture.appendingPathComponent("Destination", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        try Data("recursive move".utf8).write(to: nested.appendingPathComponent("payload.txt"))

        let (target, url) = try await preparedTarget(named: "Folder", under: scanned)
        let execution = try await MacGatheredFileActions.prepareMove(
            url, to: destination, sourceIsDirectory: true, decide: Self.noCollision
        )
        try await target.revalidate()
        try await MacGatheredFileActions.executeMove(url, execution: execution)

        let movedPayload = destination.appendingPathComponent("Folder/Nested/payload.txt")
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
        XCTAssertEqual(try Data(contentsOf: movedPayload), Data("recursive move".utf8))
    }

    func testNativeTrashMovesTemporaryFixtureAndCanBeRestored() async throws {
        let fixture = FileManager.default.temporaryDirectory
            .appendingPathComponent("diskit-gather-trash-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: fixture, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: fixture) }
        let source = fixture.appendingPathComponent("trash-me.txt")
        try Data("trash fixture".utf8).write(to: source)

        let trashed = try await MacNativeGatheredFileOperation.moveToTrash(source)
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: trashed.path))

        try FileManager.default.moveItem(at: trashed, to: source)
        XCTAssertEqual(try Data(contentsOf: source), Data("trash fixture".utf8))
    }

    func testNativeTrashMovesTemporaryDirectorySubtreeAndCanBeRestored() async throws {
        let fixture = FileManager.default.temporaryDirectory
            .appendingPathComponent("diskit-gather-trash-directory-\(UUID().uuidString)", isDirectory: true)
        let source = fixture.appendingPathComponent("Folder", isDirectory: true)
        let nested = source.appendingPathComponent("Nested", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: fixture) }
        let payload = nested.appendingPathComponent("payload.txt")
        try Data("trash directory fixture".utf8).write(to: payload)

        let trashed = try await MacNativeGatheredFileOperation.moveToTrash(source)
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
        XCTAssertEqual(
            try Data(contentsOf: trashed.appendingPathComponent("Nested/payload.txt")),
            Data("trash directory fixture".utf8)
        )

        try FileManager.default.moveItem(at: trashed, to: source)
        XCTAssertEqual(try Data(contentsOf: payload), Data("trash directory fixture".utf8))
    }

    func testConfirmedPermanentDeleteRemovesOnlyTemporaryFixture() async throws {
        let fixture = FileManager.default.temporaryDirectory
            .appendingPathComponent("diskit-gather-delete-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: fixture, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: fixture) }
        let source = fixture.appendingPathComponent("delete-me.txt")
        try Data("delete fixture".utf8).write(to: source)

        try await MacNativeGatheredFileOperation.permanentlyDeleteConfirmed(source)
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.path))
    }

    func testConfirmedPermanentDeleteRemovesTemporaryDirectorySubtree() async throws {
        let fixture = FileManager.default.temporaryDirectory
            .appendingPathComponent("diskit-gather-delete-directory-\(UUID().uuidString)", isDirectory: true)
        let source = fixture.appendingPathComponent("Folder", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: fixture) }
        try Data("delete directory fixture".utf8).write(
            to: source.appendingPathComponent("payload.txt")
        )

        try await MacNativeGatheredFileOperation.permanentlyDeleteConfirmed(source)
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.path))
    }

    func testCancellingAFolderDeleteKeepsTheRestAsAPartialOutcome() async throws {
        let fixture = try temporaryFixture("diskit-gather-delete-cancel")
        defer { try? FileManager.default.removeItem(at: fixture) }
        let source = fixture.appendingPathComponent("Folder", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
        let files = ["a", "b", "c", "d", "e"]
        for name in files { try Data(name.utf8).write(to: source.appendingPathComponent(name)) }
        let removals = CancelAtSecondRemoval()
        let task = Task {
            try await MacNativeGatheredFileOperation.permanentlyDeleteConfirmed(source) { url in
                guard files.contains(url.lastPathComponent) else { return }
                removals.reach()
            }
        }
        removals.set(task)
        do {
            try await task.value
            XCTFail("a cancelled folder Delete must not report success")
        } catch let error as MacGatheredFileError {
            XCTAssertEqual(error.kind, .partial)
            XCTAssertEqual(error.message.key, .operation_delete_failed)
        } catch { XCTFail("unexpected \(error)") }
        // The folder keeps its name and every file not yet removed.
        XCTAssertEqual(removals.count, 2, "the removal went on to later files")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: source.path).count, files.count - 2)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.path), ["Folder"])
    }

    func testDeleteCancelledBeforeItStartsRemovesNothing() async throws {
        let fixture = try temporaryFixture("diskit-gather-delete-cancel-early")
        defer { try? FileManager.default.removeItem(at: fixture) }
        let source = fixture.appendingPathComponent("Folder", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
        try Data("kept".utf8).write(to: source.appendingPathComponent("kept.txt"))
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await MacNativeGatheredFileOperation.permanentlyDeleteConfirmed(source)
        }
        do {
            try await task.value
            XCTFail("a Delete cancelled before it starts must not report success")
        } catch is CancellationError {} catch { XCTFail("unexpected \(error)") }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: source.path), ["kept.txt"])
    }

    func testMoveCollisionPrimitivesReplaceAndChooseDeterministicCopyName() async throws {
        let fixture = FileManager.default.temporaryDirectory
            .appendingPathComponent("diskit-gather-collision-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: fixture, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: fixture) }

        let source = fixture.appendingPathComponent("incoming.txt")
        let destination = fixture.appendingPathComponent("report.txt")
        try Data("new".utf8).write(to: source)
        try Data("old".utf8).write(to: destination)

        XCTAssertEqual(
            try MacNativeGatheredFileOperation.keepBothDestination(for: destination).lastPathComponent,
            "report copy.txt"
        )
        let directoryDestination = fixture.appendingPathComponent(
            "Archive.v1",
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: directoryDestination,
            withIntermediateDirectories: false
        )
        XCTAssertEqual(
            try MacNativeGatheredFileOperation.keepBothDestination(
                for: directoryDestination,
                isDirectory: true
            ).lastPathComponent,
            "Archive.v1 copy"
        )
        try Data("first copy".utf8).write(
            to: fixture.appendingPathComponent("report copy.txt")
        )
        XCTAssertEqual(
            try MacNativeGatheredFileOperation.keepBothDestination(for: destination).lastPathComponent,
            "report copy 2.txt"
        )

        let destinationIdentity = try MacNativeGatheredFileOperation.replacementIdentity(
            of: destination
        )
        try await MacNativeGatheredFileOperation.replaceByMoving(
            source,
            destination: destination,
            expectedDestinationIdentity: destinationIdentity
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
        XCTAssertEqual(try Data(contentsOf: destination), Data("new".utf8))
    }

    func testMoveCollisionReplacementRejectsChangedDestinationIdentity() async throws {
        let fixture = FileManager.default.temporaryDirectory
            .appendingPathComponent("diskit-gather-collision-race-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: fixture, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: fixture) }

        let source = fixture.appendingPathComponent("incoming.txt")
        let destination = fixture.appendingPathComponent("report.txt")
        let replacement = fixture.appendingPathComponent("replacement.txt")
        try Data("incoming".utf8).write(to: source)
        try Data("confirmed destination".utf8).write(to: destination)
        let confirmedIdentity = try MacNativeGatheredFileOperation.replacementIdentity(
            of: destination
        )
        try Data("new destination".utf8).write(to: replacement)
        _ = try FileManager.default.replaceItemAt(
            destination,
            withItemAt: replacement,
            backupItemName: nil
        )

        do {
            try await MacNativeGatheredFileOperation.replaceByMoving(
                source,
                destination: destination,
                expectedDestinationIdentity: confirmedIdentity
            )
            XCTFail("A changed destination must not be replaced.")
        } catch {
            XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
            XCTAssertEqual(try Data(contentsOf: source), Data("incoming".utf8))
            XCTAssertEqual(try Data(contentsOf: destination), Data("new destination".utf8))
        }
    }

    // Keep Both names a copy with the copy names the app supplies in
    // the UI language, before a file's extension.
    func testKeepBothNamesCopiesWithTheSuppliedCopyNames() async throws {
        let fixture = try temporaryFixture("diskit-gather-copy-names")
        defer { try? FileManager.default.removeItem(at: fixture) }
        let incoming = fixture.appendingPathComponent("Incoming", isDirectory: true)
        try FileManager.default.createDirectory(at: incoming, withIntermediateDirectories: false)
        let source = incoming.appendingPathComponent("report.txt")
        let destination = fixture.appendingPathComponent("report.txt")
        try Data("new".utf8).write(to: source)
        try Data("old".utf8).write(to: destination)
        let german = (suffix: " Kopie", number: " Kopie {number}")

        XCTAssertEqual(try MacNativeGatheredFileOperation.keepBothDestination(
            for: destination, copyNames: german).lastPathComponent, "report Kopie.txt")
        try Data("first copy".utf8).write(to: fixture.appendingPathComponent("report Kopie.txt"))
        let execution = try await MacGatheredFileActions.prepareMove(
            source, to: fixture, sourceIsDirectory: false, copyNames: german
        ) { _, _, _ in .keepBoth }
        guard case let .move(target) = execution else { return XCTFail("Keep Both must move: \(execution)") }
        XCTAssertEqual(target.lastPathComponent, "report Kopie 2.txt")
    }

    // MARK: Preparation, identity changes and cancellation before mutation

    func testMovePreparationSkipsWithReasonsAndOffersReplaceOnlyForRegularFiles() async throws {
        let fixture = try temporaryFixture("diskit-gather-prepare")
        defer { try? FileManager.default.removeItem(at: fixture) }
        let folder = fixture.appendingPathComponent("Folder", isDirectory: true)
        let inner = folder.appendingPathComponent("Inner", isDirectory: true)
        let destination = fixture.appendingPathComponent("Destination", isDirectory: true)
        try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: destination.appendingPathComponent("Folder", isDirectory: true),
            withIntermediateDirectories: true
        )
        let file = fixture.appendingPathComponent("report.txt")
        try Data("source".utf8).write(to: file)
        try Data("existing".utf8).write(to: destination.appendingPathComponent("report.txt"))

        let sameFolder = await skipKey {
            _ = try await MacGatheredFileActions.prepareMove(
                file, to: fixture, sourceIsDirectory: false, decide: Self.noCollision)
        }
        XCTAssertEqual(sameFolder, .operation_macos_same_folder)
        let descendant = await skipKey {
            _ = try await MacGatheredFileActions.prepareMove(
                folder, to: inner, sourceIsDirectory: true, decide: Self.noCollision)
        }
        XCTAssertEqual(descendant, .operation_macos_descendant_move)

        let asked = DecisionLog()
        let skipped = await skipKey {
            _ = try await MacGatheredFileActions.prepareMove(
                file, to: destination, sourceIsDirectory: false
            ) { name, isDirectory, allowsReplace in
                asked.append(name, isDirectory, allowsReplace)
                return .skip
            }
        }
        XCTAssertEqual(skipped, .operation_skipped)
        let unsafe = await skipKey {
            _ = try await MacGatheredFileActions.prepareMove(
                folder, to: destination, sourceIsDirectory: true
            ) { name, isDirectory, allowsReplace in
                asked.append(name, isDirectory, allowsReplace)
                return .replace
            }
        }
        XCTAssertEqual(unsafe, .operation_macos_unsafe_replacement)
        XCTAssertEqual(asked.entries, ["report.txt file replace", "Folder folder no-replace"])

        let keepBoth = try await MacGatheredFileActions.prepareMove(
            file, to: destination, sourceIsDirectory: false
        ) { _, _, _ in .keepBoth }
        guard case let .move(copy) = keepBoth else { return XCTFail("Keep Both must move: \(keepBoth)") }
        XCTAssertEqual(copy.lastPathComponent, "report copy.txt")
        XCTAssertEqual(try Data(contentsOf: file), Data("source".utf8))
    }

    func testDanglingLinkAtTheDestinationNameIsACollisionWithoutReplace() async throws {
        let fixture = try temporaryFixture("diskit-gather-dangling")
        defer { try? FileManager.default.removeItem(at: fixture) }
        let destination = fixture.appendingPathComponent("Destination", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        let source = fixture.appendingPathComponent("report.txt")
        try Data("incoming".utf8).write(to: source)
        let link = destination.appendingPathComponent("report.txt")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "missing")

        let asked = DecisionLog()
        let skipped = await skipKey {
            _ = try await MacGatheredFileActions.prepareMove(
                source, to: destination, sourceIsDirectory: false
            ) { name, isDirectory, allowsReplace in
                asked.append(name, isDirectory, allowsReplace)
                return .skip
            }
        }
        XCTAssertEqual(skipped, .operation_skipped)
        XCTAssertEqual(asked.entries, ["report.txt file no-replace"])

        let folder = fixture.appendingPathComponent("Folder", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(
            atPath: destination.appendingPathComponent("Folder").path, withDestinationPath: "missing")
        let folderSkipped = await skipKey {
            _ = try await MacGatheredFileActions.prepareMove(
                folder, to: destination, sourceIsDirectory: true
            ) { name, isDirectory, allowsReplace in
                asked.append(name, isDirectory, allowsReplace)
                return .skip
            }
        }
        XCTAssertEqual(folderSkipped, .operation_skipped)
        XCTAssertEqual(asked.entries.last, "Folder folder no-replace")

        let keepBoth = try await MacGatheredFileActions.prepareMove(
            source, to: destination, sourceIsDirectory: false
        ) { _, _, _ in .keepBoth }
        guard case let .move(copy) = keepBoth else { return XCTFail("Keep Both must move: \(keepBoth)") }
        XCTAssertEqual(copy.lastPathComponent, "report copy.txt")
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link.path), "missing")
        XCTAssertEqual(try Data(contentsOf: source), Data("incoming".utf8))
    }

    func testKeepBothNeverPicksANameADanglingLinkOccupies() async throws {
        let fixture = try temporaryFixture("diskit-gather-dangling-copy")
        defer { try? FileManager.default.removeItem(at: fixture) }
        let destination = fixture.appendingPathComponent("Destination", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        let source = fixture.appendingPathComponent("report.txt")
        try Data("incoming".utf8).write(to: source)
        try Data("existing".utf8).write(to: destination.appendingPathComponent("report.txt"))
        let link = destination.appendingPathComponent("report copy.txt")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "missing")

        let keepBoth = try await MacGatheredFileActions.prepareMove(
            source, to: destination, sourceIsDirectory: false
        ) { _, _, _ in .keepBoth }
        guard case let .move(copy) = keepBoth else { return XCTFail("Keep Both must move: \(keepBoth)") }
        XCTAssertEqual(copy.lastPathComponent, "report copy 2.txt")
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link.path), "missing")
    }

    func testDestinationNameLookupFailureIsReportedNotTreatedAsAbsent() async throws {
        try XCTSkipIf(geteuid() == 0, "root can search an unsearchable folder")
        let fixture = try temporaryFixture("diskit-gather-lookup")
        let destination = fixture.appendingPathComponent("Unsearchable", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        let source = fixture.appendingPathComponent("report.txt")
        try Data("kept".utf8).write(to: source)
        XCTAssertEqual(chmod(destination.path, 0o000), 0)
        defer {
            _ = chmod(destination.path, 0o755)
            try? FileManager.default.removeItem(at: fixture)
        }

        do {
            _ = try await MacGatheredFileActions.prepareMove(
                source, to: destination, sourceIsDirectory: false, decide: Self.noCollision
            )
            XCTFail("A destination name that cannot be looked up must not read as free.")
        } catch {
            let underlying = (error as NSError).userInfo[NSUnderlyingErrorKey] as? NSError
            XCTAssertEqual(underlying?.domain, NSPOSIXErrorDomain, "\(error)")
            XCTAssertEqual(underlying?.code, Int(EACCES), "\(error)")
        }
        XCTAssertEqual(try Data(contentsOf: source), Data("kept".utf8))
    }

    func testCancelledCollisionDecisionChangesNothing() async throws {
        let fixture = try temporaryFixture("diskit-gather-cancel")
        defer { try? FileManager.default.removeItem(at: fixture) }
        let destination = fixture.appendingPathComponent("Destination", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let source = fixture.appendingPathComponent("report.txt")
        let existing = destination.appendingPathComponent("report.txt")
        try Data("incoming".utf8).write(to: source)
        try Data("existing".utf8).write(to: existing)

        do {
            _ = try await MacGatheredFileActions.prepareMove(
                source, to: destination, sourceIsDirectory: false
            ) { _, _, _ in throw CancellationError() }
            XCTFail("A cancelled decision must stop the Move.")
        } catch is CancellationError {
        }
        XCTAssertEqual(try Data(contentsOf: source), Data("incoming".utf8))
        XCTAssertEqual(try Data(contentsOf: existing), Data("existing".utf8))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.path), ["report.txt"])
    }

    func testSourceReplacedAfterPreparationFailsRevalidationBeforeMutation() async throws {
        let fixture = try temporaryFixture("diskit-gather-source-change")
        defer { try? FileManager.default.removeItem(at: fixture) }
        let scanned = fixture.appendingPathComponent("Scanned", isDirectory: true)
        let destination = fixture.appendingPathComponent("Destination", isDirectory: true)
        try FileManager.default.createDirectory(at: scanned, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let source = scanned.appendingPathComponent("move-me.txt")
        try Data("scanned".utf8).write(to: source)

        let (target, url) = try await preparedTarget(named: "move-me.txt", under: scanned)
        _ = try await MacGatheredFileActions.prepareMove(
            url, to: destination, sourceIsDirectory: false, decide: Self.noCollision
        )
        // Another object takes the name; both exist at once, so the identity differs.
        let other = scanned.appendingPathComponent("other.txt")
        try Data("replaced".utf8).write(to: other)
        XCTAssertEqual(rename(other.path, source.path), 0)

        do {
            try await target.revalidate()
            XCTFail("A replaced source must fail revalidation before the Move.")
        } catch {}
        XCTAssertEqual(try Data(contentsOf: source), Data("replaced".utf8))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.path), [])
    }

    func testDestinationChangedAfterReplaceConfirmationIsNotReplaced() async throws {
        let fixture = try temporaryFixture("diskit-gather-destination-change")
        defer { try? FileManager.default.removeItem(at: fixture) }
        let destination = fixture.appendingPathComponent("Destination", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let source = fixture.appendingPathComponent("report.txt")
        let existing = destination.appendingPathComponent("report.txt")
        try Data("incoming".utf8).write(to: source)
        try Data("confirmed".utf8).write(to: existing)

        let execution = try await MacGatheredFileActions.prepareMove(
            source, to: destination, sourceIsDirectory: false
        ) { _, _, allowsReplace in
            XCTAssertTrue(allowsReplace)
            return .replace
        }
        guard case .replace = execution else { return XCTFail("Replace must be prepared: \(execution)") }
        let newer = destination.appendingPathComponent("newer.txt")
        try Data("changed after confirmation".utf8).write(to: newer)
        XCTAssertEqual(rename(newer.path, existing.path), 0)

        do {
            try await MacGatheredFileActions.executeMove(source, execution: execution)
            XCTFail("A changed destination must not be replaced.")
        } catch let error as MacGatheredFileError {
            XCTAssertEqual(error, MacGatheredFileError(.failed, ProductMessage(.operation_macos_replacement_changed)))
        }
        XCTAssertEqual(try Data(contentsOf: source), Data("incoming".utf8))
        XCTAssertEqual(try Data(contentsOf: existing), Data("changed after confirmation".utf8))
    }

    // MARK: Permission failures

    func testMoveIntoUnwritableFolderIsAPlainFailureThatKeepsTheSource() async throws {
        try XCTSkipIf(geteuid() == 0, "root can write an unwritable folder")
        let fixture = try temporaryFixture("diskit-gather-permission")
        let destination = fixture.appendingPathComponent("Locked", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let source = fixture.appendingPathComponent("move-me.txt")
        try Data("kept".utf8).write(to: source)
        XCTAssertEqual(chmod(destination.path, 0o555), 0)
        defer {
            _ = chmod(destination.path, 0o755)
            try? FileManager.default.removeItem(at: fixture)
        }

        let execution = try await MacGatheredFileActions.prepareMove(
            source, to: destination, sourceIsDirectory: false, decide: Self.noCollision
        )
        do {
            try await MacGatheredFileActions.executeMove(source, execution: execution)
            XCTFail("A Move into an unwritable folder must fail.")
        } catch {
            XCTAssertFalse(error is MacGatheredFileError, "nothing changed, so it is not partial: \(error)")
            XCTAssertEqual((error as NSError).code, CocoaError.fileWriteNoPermission.rawValue, "\(error)")
        }
        XCTAssertEqual(try Data(contentsOf: source), Data("kept".utf8))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.path), [])
    }

    func testTrashOutOfUnwritableFolderFailsWithReasonAndKeepsTheItem() async throws {
        try XCTSkipIf(geteuid() == 0, "root can write an unwritable folder")
        let fixture = try temporaryFixture("diskit-gather-trash-permission")
        let locked = fixture.appendingPathComponent("Locked", isDirectory: true)
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
        let source = locked.appendingPathComponent("trash-me.txt")
        try Data("kept".utf8).write(to: source)
        XCTAssertEqual(chmod(locked.path, 0o555), 0)
        defer {
            _ = chmod(locked.path, 0o755)
            try? FileManager.default.removeItem(at: fixture)
        }

        do {
            try await MacGatheredFileActions.moveToTrash(source)
            XCTFail("Trash out of an unwritable folder must fail.")
        } catch let error as MacGatheredFileError {
            XCTAssertEqual(error.kind, .failed)
            XCTAssertEqual(error.message.key, .operation_macos_trash_failed)
            XCTAssertFalse(error.message.arguments["detail", default: ""].isEmpty)
        }
        XCTAssertEqual(try Data(contentsOf: source), Data("kept".utf8))
    }

    // MARK: Cross-volume replacement

    func testCrossVolumeReplacementThatCannotRemoveTheSourceIsPartial() async throws {
        try XCTSkipIf(geteuid() == 0, "root can write an unwritable folder")
        let other = try crossVolumeFixture()
        defer { try? FileManager.default.removeItem(at: other) }
        let fixture = try temporaryFixture("diskit-gather-cross-partial")
        let locked = fixture.appendingPathComponent("Locked", isDirectory: true)
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
        let source = locked.appendingPathComponent("report.txt")
        let existing = other.appendingPathComponent("report.txt")
        try Data("incoming".utf8).write(to: source)
        try Data("existing".utf8).write(to: existing)
        // The source stays readable but cannot be removed from its folder.
        XCTAssertEqual(chmod(locked.path, 0o555), 0)
        defer {
            _ = chmod(locked.path, 0o755)
            try? FileManager.default.removeItem(at: fixture)
        }

        let execution = try await MacGatheredFileActions.prepareMove(
            source, to: other, sourceIsDirectory: false
        ) { _, _, _ in .replace }
        do {
            try await MacGatheredFileActions.executeMove(source, execution: execution)
            XCTFail("A replacement that keeps its source must be partial.")
        } catch let error as MacGatheredFileError {
            XCTAssertEqual(error.kind, .partial)
            XCTAssertEqual(error.message.key, .operation_macos_partial_replacement)
        }
        XCTAssertEqual(try Data(contentsOf: existing), Data("incoming".utf8))
        XCTAssertEqual(try Data(contentsOf: source), Data("incoming".utf8))
    }

    func testCrossVolumeReplacementOnAFullVolumeFailsAndChangesNeitherSide() async throws {
        let other = try crossVolumeFixture()
        defer { try? FileManager.default.removeItem(at: other) }
        let available = try XCTUnwrap(
            other.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity
        )
        let limit = 256 * 1_048_576
        try XCTSkipIf(available > limit, "the cross-volume root has \(available) free bytes; a full-volume check needs at most \(limit)")
        let fixture = try temporaryFixture("diskit-gather-cross-full")
        defer { try? FileManager.default.removeItem(at: fixture) }
        let source = fixture.appendingPathComponent("report.txt")
        let existing = other.appendingPathComponent("report.txt")
        // Non-zero bytes, so no file system can store the copy sparsely.
        let incoming = Data(repeating: 0x5A, count: available + 4 * 1_048_576)
        try incoming.write(to: source)
        try Data("existing".utf8).write(to: existing)

        let execution = try await MacGatheredFileActions.prepareMove(
            source, to: other, sourceIsDirectory: false
        ) { _, _, _ in .replace }
        do {
            try await MacGatheredFileActions.executeMove(source, execution: execution)
            XCTFail("A copy larger than the free space must fail.")
        } catch {
            XCTAssertFalse(error is MacGatheredFileError, "nothing was replaced, so it is not partial: \(error)")
            let underlying = (error as NSError).userInfo[NSUnderlyingErrorKey] as? NSError
            XCTAssertTrue(
                (error as NSError).code == CocoaError.fileWriteOutOfSpace.rawValue
                    || underlying?.code == Int(ENOSPC),
                "expected an out-of-space failure: \(error)"
            )
        }
        XCTAssertEqual(try Data(contentsOf: existing), Data("existing".utf8))
        XCTAssertEqual(try Data(contentsOf: source), incoming)
        // The partial staged copy is removed: the volume gets its space back.
        let after = try XCTUnwrap(URL(fileURLWithPath: other.path)
            .resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity)
        XCTAssertGreaterThan(after, available - 1_048_576)
    }

    func testCrossVolumeReplacementMovesTheFileAndLeavesNothingInItsFolder() async throws {
        let other = try crossVolumeFixture()
        defer { try? FileManager.default.removeItem(at: other) }
        let fixture = try temporaryFixture("diskit-gather-cross-replace")
        defer { try? FileManager.default.removeItem(at: fixture) }
        let source = fixture.appendingPathComponent("report.txt")
        let existing = other.appendingPathComponent("report.txt")
        try Data("incoming".utf8).write(to: source)
        try Data("existing".utf8).write(to: existing)

        let execution = try await MacGatheredFileActions.prepareMove(
            source, to: other, sourceIsDirectory: false
        ) { _, _, _ in .replace }
        try await MacGatheredFileActions.executeMove(source, execution: execution)

        XCTAssertEqual(try Data(contentsOf: existing), Data("incoming".utf8))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.path), [])
    }

    func testCrossVolumeReplacementKeepsAFileThatTookTheSourcePathAfterTheCopy() async throws {
        let other = try crossVolumeFixture()
        defer { try? FileManager.default.removeItem(at: other) }
        let fixture = try temporaryFixture("diskit-gather-cross-swap-file")
        defer { try? FileManager.default.removeItem(at: fixture) }
        let source = fixture.appendingPathComponent("report.txt")
        let intruder = fixture.appendingPathComponent("intruder.txt")
        try Data("incoming".utf8).write(to: source)
        try Data("not selected".utf8).write(to: intruder)

        try await replaceChangingSourceAfterCopy(source, in: other) {
            XCTAssertEqual(rename(intruder.path, source.path), 0)
        }
        XCTAssertEqual(try Data(contentsOf: source), Data("not selected".utf8))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.path), ["report.txt"])
    }

    func testCrossVolumeReplacementKeepsAFolderThatTookTheSourcePathAfterTheCopy() async throws {
        let other = try crossVolumeFixture()
        defer { try? FileManager.default.removeItem(at: other) }
        let fixture = try temporaryFixture("diskit-gather-cross-swap-folder")
        defer { try? FileManager.default.removeItem(at: fixture) }
        let source = fixture.appendingPathComponent("report.txt")
        let movedAway = fixture.appendingPathComponent("moved-away.txt")
        let intruder = fixture.appendingPathComponent("Intruder", isDirectory: true)
        try Data("incoming".utf8).write(to: source)
        try FileManager.default.createDirectory(at: intruder, withIntermediateDirectories: false)
        try Data("not selected".utf8).write(to: intruder.appendingPathComponent("inner.txt"))

        try await replaceChangingSourceAfterCopy(source, in: other) {
            XCTAssertEqual(rename(source.path, movedAway.path), 0)
            XCTAssertEqual(rename(intruder.path, source.path), 0)
        }
        XCTAssertEqual(
            try Data(contentsOf: source.appendingPathComponent("inner.txt")),
            Data("not selected".utf8)
        )
        XCTAssertEqual(try Data(contentsOf: movedAway), Data("incoming".utf8))
        XCTAssertEqual(
            Set(try FileManager.default.contentsOfDirectory(atPath: fixture.path)),
            ["report.txt", "moved-away.txt"]
        )
    }

    func testCrossVolumeReplacementReportsAStagingFolderItCannotRemove() async throws {
        try XCTSkipIf(geteuid() == 0, "root can write an unwritable folder")
        let other = try crossVolumeFixture()
        defer { try? FileManager.default.removeItem(at: other) }
        let fixture = try temporaryFixture("diskit-gather-cross-staging")
        defer { try? FileManager.default.removeItem(at: fixture) }
        let source = fixture.appendingPathComponent("report.txt")
        let existing = other.appendingPathComponent("report.txt")
        let newer = other.appendingPathComponent("newer.txt")
        try Data("incoming".utf8).write(to: source)
        try Data("existing".utf8).write(to: existing)
        try Data("changed after confirmation".utf8).write(to: newer)
        let identity = try MacNativeGatheredFileOperation.replacementIdentity(of: existing)
        let staging = RecordedURL()
        defer {
            if let folder = staging.url {
                _ = chmod(folder.deletingLastPathComponent().path, 0o755)
                try? FileManager.default.removeItem(at: folder)
            }
        }

        do {
            try await MacNativeGatheredFileOperation.replaceByMoving(
                source, destination: existing, expectedDestinationIdentity: identity
            ) { staged in
                // The destination changes, so nothing is replaced, and the
                // staging folder can no longer be removed from its parent.
                let folder = staged.deletingLastPathComponent()
                staging.url = folder
                XCTAssertEqual(rename(newer.path, existing.path), 0)
                XCTAssertEqual(chmod(folder.deletingLastPathComponent().path, 0o555), 0)
            }
            XCTFail("A staging folder left behind must make the outcome partial.")
        } catch let error as MacGatheredFileError {
            XCTAssertEqual(error.kind, .partial)
            let detail = error.message.english
            let folder = try XCTUnwrap(staging.url)
            XCTAssertTrue(detail.contains(folder.path), "the staging folder is named: \(detail)")
            XCTAssertTrue(
                detail.contains(ProductMessage(.operation_macos_replacement_changed).english),
                "the primary error is kept: \(detail)"
            )
        }
        XCTAssertEqual(try Data(contentsOf: source), Data("incoming".utf8))
        XCTAssertEqual(try Data(contentsOf: existing), Data("changed after confirmation".utf8))
    }

    // MARK: Helpers

    /// Replaces `report.txt` in `folder` with `source` across volumes, running
    /// `change` once the source has been copied. The copy replaces the
    /// destination, but the outcome must be partial, never success.
    private func replaceChangingSourceAfterCopy(
        _ source: URL,
        in folder: URL,
        change: @escaping @Sendable () -> Void
    ) async throws {
        let existing = folder.appendingPathComponent("report.txt")
        try Data("existing".utf8).write(to: existing)
        let execution = try await MacGatheredFileActions.prepareMove(
            source, to: folder, sourceIsDirectory: false
        ) { _, _, _ in .replace }
        guard case let .replace(destination, identity) = execution else {
            return XCTFail("Replace must be prepared: \(execution)")
        }
        do {
            try await MacNativeGatheredFileOperation.replaceByMoving(
                source, destination: destination, expectedDestinationIdentity: identity
            ) { _ in change() }
            XCTFail("A source that changed after the copy must not be reported as moved.")
        } catch let error as MacGatheredFileError {
            XCTAssertEqual(error.kind, .partial)
            XCTAssertEqual(error.message.key, .operation_macos_partial_replacement)
        }
        XCTAssertEqual(try Data(contentsOf: existing), Data("incoming".utf8))
    }

    private final class RecordedURL: @unchecked Sendable {
        private let lock = NSLock()
        private var value: URL?
        var url: URL? {
            get { lock.withLock { value } }
            set { lock.withLock { value = newValue } }
        }
    }

    /// Counts the files a Delete reaches and cancels the task running it as
    /// the second is reached, after that task has been set.
    private final class CancelAtSecondRemoval: @unchecked Sendable {
        private let lock = NSLock()
        private let assigned = DispatchSemaphore(value: 0)
        private var task: Task<Void, Error>?
        private var reached = 0
        var count: Int { lock.withLock { reached } }
        func set(_ task: Task<Void, Error>) {
            lock.withLock { self.task = task }
            assigned.signal()
        }
        func reach() {
            guard lock.withLock({ reached += 1; return reached }) == 2 else { return }
            assigned.wait()
            lock.withLock { task }?.cancel()
        }
    }

    private static func noCollision(
        _ name: String, _ isDirectory: Bool, _ allowsReplace: Bool
    ) async throws -> MacGatheredMoveCollisionDecision {
        XCTFail("unexpected collision for \(name)")
        return .skip
    }

    private final class DecisionLog: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [String] = []
        func append(_ name: String, _ isDirectory: Bool, _ allowsReplace: Bool) {
            lock.withLock {
                values.append("\(name) \(isDirectory ? "folder" : "file") \(allowsReplace ? "replace" : "no-replace")")
            }
        }
        var entries: [String] { lock.withLock { values } }
    }

    private func skipKey(_ body: () async throws -> Void) async -> ProductMessageKey? {
        do {
            try await body()
            XCTFail("expected a skip")
            return nil
        } catch let error as MacGatheredFileError {
            XCTAssertEqual(error.kind, .skipped)
            return error.message.key
        } catch {
            XCTFail("expected a skip: \(error)")
            return nil
        }
    }

    private func temporaryFixture(_ prefix: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    /// A fresh folder beneath `DISKIT_TEST_CROSS_VOLUME_ROOT`, which must be
    /// on a different volume from the temporary folder.
    private func crossVolumeFixture() throws -> URL {
        let configured = ProcessInfo.processInfo.environment["DISKIT_TEST_CROSS_VOLUME_ROOT"]
        try XCTSkipUnless(
            configured != nil,
            "Set DISKIT_TEST_CROSS_VOLUME_ROOT to a writable folder on another volume to run this check."
        )
        let root = URL(fileURLWithPath: configured!, isDirectory: true)
        let key = URLResourceKey.volumeIdentifierKey
        let rootVolume = try root.resourceValues(forKeys: [key]).volumeIdentifier as? NSObject
        let localVolume = try FileManager.default.temporaryDirectory
            .resourceValues(forKeys: [key]).volumeIdentifier as? NSObject
        try XCTSkipIf(
            rootVolume == nil || rootVolume == localVolume,
            "DISKIT_TEST_CROSS_VOLUME_ROOT=\(root.path) is not on another volume."
        )
        let url = root.appendingPathComponent("diskit-gathered-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    /// Scans `root` with this adapter and returns the retained inspection
    /// target for a top-level item with the URL Gather derives from it.
    private func preparedTarget(named name: String, under root: URL) async throws -> (InspectionTarget, URL) {
        let service = ScanService()
        let handle = try await service.startScan(ScanRequest(
            root: MacMetadataAdapter().scanRootToken(atPath: root.path)
        ))
        scan: for await event in handle.events {
            switch event {
            case .finished: break scan
            case .failed, .cancelled: XCTFail("the scan did not finish: \(event)"); break scan
            case .started, .changed, .snapshotInvalidated: continue
            }
        }
        let hierarchy = try await service.projection(HierarchyQuery(
            scan: handle.id,
            focusedNode: NodeID(rawValue: 0),
            visibleDepth: 1
        ))
        let node = try XCTUnwrap(hierarchy.items.first { $0.displayName == name }?.record.id)
        let target = try await service.inspectionTarget(scan: handle.id, node: node)
        try await target.revalidate()
        return (target, try MacGatheredFileActions.url(for: target, under: root))
    }
}
