import XCTest
import DiskitScanner
import DiskitLocalization
@testable import DiskitProductCore

private actor GatheredTrace {
    var events: [String] = []
    func append(_ event: String) { events.append(event) }
}

@MainActor
final class GatheredCoordinationTests: XCTestCase {
    private func item(_ id: UInt32) -> GatheredItem {
        GatheredItem(id: NodeID(rawValue: id), name: "file-\(id)", relativeParentPath: "",
                     bytes: 10, kind: .regularFile, ancestry: [NodeID(rawValue: 0)])
    }
    private func outcome(_ id: UInt32, _ result: GatheredOutcomeStatus) -> GatheredOutcome {
        GatheredOutcome(id: NodeID(rawValue: id), result: result, message: "fixture")
    }

    func testSessionEligibilityOrderedProgressAndRunIsolation() throws {
        var state = GatheredSessionState()
        XCTAssertFalse(state.canRun(scanState: .completed))
        for id: UInt32 in 1...3 { XCTAssertTrue(state.toggle(item(id), epoch: state.epoch)) }
        for scanState: CoreScanState? in [nil, .active, .cancelling(.requested), .cancelled(.requested)] {
            XCTAssertNil(state.begin(scanState: scanState))
        }
        XCTAssertTrue(state.canRun(scanState: .stale))
        let run = try XCTUnwrap(state.begin(scanState: .stale))
        XCTAssertNil(state.begin(scanState: .completed))
        XCTAssertFalse(state.clear(resetMode: true))
        XCTAssertFalse(state.remove(NodeID(rawValue: 1)))
        XCTAssertFalse(state.toggle(item(4), epoch: run))
        XCTAssertFalse(state.record(outcome(2, .succeeded), run: run))
        XCTAssertTrue(state.record(outcome(1, .failed), run: run))
        XCTAssertFalse(state.record(outcome(1, .failed), run: run))
        XCTAssertTrue(state.record(outcome(2, .partial), run: run))
        XCTAssertTrue(state.record(outcome(3, .cancelled), run: run))
        XCTAssertEqual(state.completed, 3)
        XCTAssertEqual(state.total, 3)
        XCTAssertEqual(state.mutated.items.map(\.id.rawValue), [2])
        state.finish(run: run + 1)
        XCTAssertTrue(state.running)
        state.finish(run: run)
        XCTAssertTrue(state.canRun(scanState: .stale))
        let next = try XCTUnwrap(state.begin(scanState: .stale))
        XCTAssertTrue(state.outcomes.isEmpty)
        XCTAssertFalse(state.record(outcome(1, .succeeded), run: run))
        state.finish(run: next, error: ProductMessage(.operation_retained_unavailable))
        XCTAssertEqual(state.errorMessage?.key, .operation_retained_unavailable)
        state.mode = true
        state.clear()
        XCTAssertTrue(state.mode)
        XCTAssertEqual(state.mutated.items.count, 1)
        XCTAssertFalse(state.toggle(item(1), epoch: run))
        state.clear(resetMode: true)
        XCTAssertFalse(state.mode)
        XCTAssertTrue(state.mutated.items.isEmpty)
    }

    /// A toggle removes only the outcomes of the IDs that leave the collection,
    /// in place, and reports those IDs to the host.
    func testToggleDropsOnlyTheOutcomesOfItemsThatLeave() throws {
        let root = NodeID(rawValue: 0), folderID = NodeID(rawValue: 10)
        let folder = GatheredItem(id: folderID, name: "folder", relativeParentPath: "", bytes: 20,
                                  kind: .directory, ancestry: [root, folderID])
        func inside(_ id: UInt32) -> GatheredItem {
            GatheredItem(id: NodeID(rawValue: id), name: "inside-\(id)", relativeParentPath: "folder", bytes: 10,
                         kind: .regularFile, ancestry: [root, folderID, NodeID(rawValue: id)])
        }
        var state = GatheredSessionState()
        for value in [inside(1), item(2), inside(3)] { XCTAssertTrue(state.toggle(value, epoch: state.epoch)) }
        let run = try XCTUnwrap(state.begin(scanState: .completed))
        for id: UInt32 in 1...3 { XCTAssertTrue(state.record(outcome(id, .failed), run: run)) }
        state.finish(run: run)
        var dropped: [UInt32] = []
        XCTAssertTrue(state.toggle(item(4), epoch: state.epoch) { dropped.append($0.rawValue) })
        XCTAssertEqual(dropped, [])
        XCTAssertEqual(Set(state.outcomes.keys.map(\.rawValue)), [1, 2, 3])
        XCTAssertTrue(state.toggle(folder, epoch: state.epoch) { dropped.append($0.rawValue) })
        XCTAssertEqual(dropped, [1, 3])
        XCTAssertEqual(Set(state.outcomes.keys.map(\.rawValue)), [2])
        XCTAssertEqual(state.collection.items.map(\.id.rawValue), [2, 4, 10])
        dropped = []
        XCTAssertFalse(state.toggle(inside(1), epoch: state.epoch) { dropped.append($0.rawValue) })
        XCTAssertTrue(state.toggle(item(2), epoch: state.epoch) { dropped.append($0.rawValue) })
        XCTAssertEqual(dropped, [2])
        XCTAssertTrue(state.outcomes.isEmpty)
    }

    func testScanResetRejectsOldPreparationAndRunDeliveries() throws {
        var state = GatheredSessionState()
        let preparation = state.epoch
        state.toggle(item(1), epoch: preparation)
        let run = try XCTUnwrap(state.begin(scanState: .completed))
        state.reset()
        XCTAssertFalse(state.running)
        XCTAssertTrue(state.collection.items.isEmpty)
        XCTAssertFalse(state.toggle(item(2), epoch: preparation))
        XCTAssertFalse(state.record(outcome(1, .succeeded), run: run))
        state.toggle(item(2), epoch: state.epoch)
        let next = try XCTUnwrap(state.begin(scanState: .completed))
        XCTAssertNotEqual(run, next)
        state.finish(run: run)
        XCTAssertTrue(state.running)
    }

    func testPreparationErrorsCannotLeakIntoNewRunOrSelection() throws {
        var state = GatheredSessionState()
        let old = state.epoch
        state.clear()
        state.preparationFailed(ProductMessage(.operation_changed), epoch: old)
        XCTAssertNil(state.errorMessage)
        state.preparationFailed(ProductMessage(.operation_changed), epoch: state.epoch)
        XCTAssertNotNil(state.errorMessage)
        state.toggle(item(1), epoch: state.epoch)
        XCTAssertNil(state.errorMessage)
        let run = try XCTUnwrap(state.begin(scanState: .completed))
        state.preparationFailed(ProductMessage(.operation_changed), epoch: run)
        XCTAssertNil(state.errorMessage)
    }

    func testDecisionDefaultsAreScopedAndInvalidAnswersLeavePromptPending() async throws {
        let decisions = GatheredDecisionCoordinator()
        decisions.begin(run: 1)
        let firstShown = expectation(description: "collision shown")
        let first = Task {
            try await decisions.request(run: 1, kind: .collision, name: "file", directory: false,
                replacementAllowed: true, didChange: { firstShown.fulfill() })
        }
        await fulfillment(of: [firstShown], timeout: 2)
        let collision = try XCTUnwrap(decisions.prompt)
        XCTAssertFalse(decisions.resolve(id: collision.id, decision: .delete, applyAll: true))
        XCTAssertEqual(decisions.prompt?.id, collision.id)
        XCTAssertTrue(decisions.resolve(id: collision.id, decision: .replace, applyAll: true))
        let firstValue = try await first.value
        XCTAssertEqual(firstValue, .replace)
        let cached = try await decisions.request(run: 1, kind: .collision, name: "second", directory: false,
            replacementAllowed: true, didChange: { XCTFail("valid Apply to all should not prompt") })
        XCTAssertEqual(cached, .replace)
        let folderShown = expectation(description: "folder replacement prohibited")
        let folder = Task {
            try await decisions.request(run: 1, kind: .collision, name: "folder", directory: true,
                replacementAllowed: false, didChange: { folderShown.fulfill() })
        }
        await fulfillment(of: [folderShown], timeout: 2)
        let folderPrompt = try XCTUnwrap(decisions.prompt)
        XCTAssertTrue(folderPrompt.directory)
        XCTAssertFalse(decisions.resolve(id: folderPrompt.id, decision: .replace, applyAll: true))
        XCTAssertFalse(decisions.resolve(id: collision.id, decision: .skip, applyAll: true))
        XCTAssertTrue(decisions.resolve(id: folderPrompt.id, decision: .keepBoth, applyAll: false))
        _ = try await folder.value
        let deleteShown = expectation(description: "delete requires separate permission")
        let deletion = Task {
            try await decisions.request(run: 1, kind: .delete, name: "folder", directory: true,
                replacementAllowed: false, didChange: { deleteShown.fulfill() })
        }
        await fulfillment(of: [deleteShown], timeout: 2)
        let deletePrompt = try XCTUnwrap(decisions.prompt)
        XCTAssertFalse(decisions.resolve(id: deletePrompt.id, decision: .keepBoth, applyAll: true))
        XCTAssertTrue(decisions.resolve(id: deletePrompt.id, decision: .delete, applyAll: true))
        _ = try await deletion.value
        let cachedDelete = try await decisions.request(run: 1, kind: .delete, name: "next", directory: false,
            replacementAllowed: false, didChange: { XCTFail("delete Apply to all should be retained") })
        XCTAssertEqual(cachedDelete, .delete)
        decisions.cancel(run: 1)
        decisions.begin(run: 2)
        let newShown = expectation(description: "new run forgets decisions")
        let next = Task {
            try await decisions.request(run: 2, kind: .delete, name: "next run", directory: false,
                replacementAllowed: false, didChange: { newShown.fulfill() })
        }
        await fulfillment(of: [newShown], timeout: 2)
        XCTAssertFalse(decisions.resolve(id: deletePrompt.id, decision: .delete, applyAll: true))
        decisions.cancel(run: 1)
        XCTAssertNotNil(decisions.prompt)
        decisions.cancel(run: 2)
        do { _ = try await next.value; XCTFail("cancelled request completed") } catch is CancellationError {} catch { XCTFail("\(error)") }
        XCTAssertNil(decisions.prompt)
    }

    func testCancellationBeforeRegistrationAndWhileAwaitingAnswer() async throws {
        let decisions = GatheredDecisionCoordinator()
        decisions.begin(run: 1)
        let early = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await decisions.request(run: 1, kind: .delete, name: "early", directory: false,
                replacementAllowed: false, didChange: {})
        }
        do { _ = try await early.value; XCTFail("pre-cancelled request completed") } catch is CancellationError {} catch { XCTFail("\(error)") }
        XCTAssertNil(decisions.prompt)
        decisions.begin(run: 2)
        let shown = expectation(description: "pending prompt")
        // didChange also fires on cancellation, so only fulfill on presentation.
        let pending = Task {
            try await decisions.request(run: 2, kind: .delete, name: "pending", directory: false,
                replacementAllowed: false, didChange: { if decisions.prompt != nil { shown.fulfill() } })
        }
        await fulfillment(of: [shown], timeout: 2)
        pending.cancel()
        do { _ = try await pending.value; XCTFail("cancelled prompt completed") } catch is CancellationError {} catch { XCTFail("\(error)") }
        XCTAssertNil(decisions.prompt)
    }

    func testNewRunReleasesOldWaiterAndRejectsItsLateAnswer() async throws {
        let decisions = GatheredDecisionCoordinator()
        decisions.begin(run: 10)
        let shown = expectation(description: "old prompt")
        let pending = Task {
            try await decisions.request(run: 10, kind: .delete, name: "old", directory: false,
                replacementAllowed: false, didChange: { shown.fulfill() })
        }
        await fulfillment(of: [shown], timeout: 2)
        let oldID = try XCTUnwrap(decisions.prompt?.id)
        decisions.begin(run: 11)
        do { _ = try await pending.value; XCTFail("replaced waiter completed") } catch is CancellationError {} catch { XCTFail("\(error)") }
        XCTAssertFalse(decisions.resolve(id: oldID, decision: .delete, applyAll: true))
        do {
            _ = try await decisions.request(run: 10, kind: .delete, name: "late", directory: false,
                replacementAllowed: false, didChange: { XCTFail("old request shown") })
            XCTFail("old request accepted")
        } catch is CancellationError {} catch { XCTFail("\(error)") }
    }

    func testStagesIsolateFailuresAndPublishEveryCancelledInput() async {
        let trace = GatheredTrace()
        let results = await GatheredOperationCoordinator.run([
            GatheredOperationInput(id: NodeID(rawValue: 1), prepare: {
                await trace.append("prepare-1"); throw GatheredActionError("prepare failed")
            }, revalidate: { XCTFail("validation after failed preparation") }, perform: { XCTFail("mutation after failed preparation") }),
            GatheredOperationInput(id: NodeID(rawValue: 2), prepare: { await trace.append("prepare-2") },
                revalidate: { await trace.append("validate-2") }, perform: { await trace.append("perform-2") }),
            GatheredOperationInput(id: NodeID(rawValue: 3), prepare: { throw CancellationError() },
                perform: { XCTFail("cancelled mutation") }),
            GatheredOperationInput(id: NodeID(rawValue: 4), prepare: { XCTFail("cancelled tail prepared") },
                perform: { XCTFail("cancelled tail mutated") })
        ]) { outcome in await trace.append("finish-\(outcome.id.rawValue)") }
        XCTAssertEqual(results.map(\.result), [.failed, .succeeded, .cancelled, .cancelled])
        let events = await trace.events
        XCTAssertEqual(events, ["prepare-1", "finish-1", "prepare-2", "validate-2", "perform-2", "finish-2", "finish-3", "finish-4"])
    }

    func testCancellationBetweenPreparationAndValidationPreventsMutation() async {
        let run = Task {
            await GatheredOperationCoordinator.run([
                GatheredOperationInput(id: NodeID(rawValue: 1), prepare: {
                    withUnsafeCurrentTask { $0?.cancel() }
                }, revalidate: { XCTFail("validation after cancellation") }, perform: { XCTFail("mutation after cancellation") })
            ]) { _ in }
        }
        let results = await run.value
        XCTAssertEqual(results.map(\.result), [.cancelled])
    }
}
