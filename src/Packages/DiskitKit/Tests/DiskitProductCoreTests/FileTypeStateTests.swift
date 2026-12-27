import XCTest
import DiskitLocalization
@testable import DiskitScanner
@testable import DiskitProductCore

@MainActor
final class FileTypeStateTests: XCTestCase {
    private func fixture(count: Int = 205) async throws -> TreeStore {
        let store = TreeStore(scanID: ScanID(rawValue: 1), root: DiscoveredEntry(displayName: "root", kind: .directory, reportedBytes: 0))
        for i in 0..<count {
            _ = try await store.insert(DiscoveredEntry(displayName: "\(i).TXT", kind: .regularFile, reportedBytes: 10), under: store.rootID)
        }
        for record in await store.snapshot().records { try await store.complete(record.id) }
        _ = await store.finishSuccess(unaccountedSpace: nil)
        return store
    }
    private func values(_ store: TreeStore, requiresIndex: Bool = true, nodes: [NodeID] = []) async throws
        -> (FileTypeScope, FileTypeHistogram, FileTypeIndex) {
        let snapshot = await store.snapshot()
        return (FileTypeScope(scan: snapshot.scan, root: store.rootID, revision: snapshot.revision,
                             representedNodes: nodes, requiresIndex: requiresIndex),
                try FileTypeAggregator.aggregate(snapshot: snapshot, root: store.rootID, representedNodes: nodes),
                try FileTypeIndex.build(snapshot: snapshot, root: store.rootID))
    }
    func testLazyEligibilityAndDisabledCompletionCache() async throws {
        let store = try await fixture(); let (scope, histogram, index) = try await values(store)
        var state = FileTypeState()
        state.synchronize(scope, scanState: .completed)
        XCTAssertNil(state.takeRequest())
        state.setEnabled(true)
        for phase in [CoreScanState.active, .cancelled(.requested), .cancelling(.requested)] {
            state.synchronize(scope, scanState: phase)
            XCTAssertEqual(state.phase, .unavailable); XCTAssertNil(state.takeRequest())
        }
        state.synchronize(scope, scanState: .stale)
        let request = try XCTUnwrap(state.takeRequest())
        XCTAssertEqual(state.phase, .computing); XCTAssertNil(state.takeRequest())
        state.setEnabled(false)
        XCTAssertTrue(state.complete(request, histogram: histogram, index: index))
        XCTAssertEqual(state.phase, .ready); XCTAssertNil(state.graph)
        state.setEnabled(true); state.synchronize(scope, scanState: .stale)
        XCTAssertNotNil(state.graph); XCTAssertNil(state.takeRequest())
    }
    func testResetAndReturningToSameScopeRejectOldResponses() async throws {
        let store = try await fixture(); let (scope, histogram, index) = try await values(store)
        var state = FileTypeState(); state.setEnabled(true); state.synchronize(scope, scanState: .completed)
        let old = try XCTUnwrap(state.takeRequest())
        state.invalidateScope(); state.synchronize(scope, scanState: .completed)
        let next = try XCTUnwrap(state.takeRequest())
        XCTAssertNotEqual(old, next)
        XCTAssertFalse(state.complete(old, histogram: histogram, index: index))
        XCTAssertFalse(state.fail(old, message: ProductMessage(.file_type_cancelled)))
        XCTAssertEqual(state.phase, .computing)
        XCTAssertTrue(state.complete(next, histogram: histogram, index: index))
        state.select(type: "txt", page: 1); state.reset()
        XCTAssertFalse(state.enabled); XCTAssertNil(state.histogram); XCTAssertNil(state.index)
        XCTAssertNil(state.scope); XCTAssertEqual(state.selectedType, ""); XCTAssertEqual(state.page, 0)
        XCTAssertFalse(state.complete(next, histogram: histogram, index: index))
    }
    func testFailureStaysVisibleUntilRetryAndOldFailureCannotWin() async throws {
        let store = try await fixture(); let (scope, histogram, index) = try await values(store)
        var state = FileTypeState(); state.setEnabled(true); state.synchronize(scope, scanState: .completed)
        let old = try XCTUnwrap(state.takeRequest())
        XCTAssertTrue(state.fail(old, message: ProductMessage(.file_type_cancelled)))
        state.synchronize(scope, scanState: .completed)
        XCTAssertNil(state.takeRequest()); XCTAssertEqual(state.phase, .failed)
        XCTAssertEqual(state.error?.key, .file_type_cancelled)
        state.setEnabled(true); XCTAssertNil(state.takeRequest())
        state.setEnabled(false); state.setEnabled(true)
        let retry = try XCTUnwrap(state.takeRequest())
        XCTAssertNotEqual(retry, old); XCTAssertNil(state.error)
        XCTAssertFalse(state.fail(old, message: ProductMessage(.file_type_cancelled)))
        XCTAssertTrue(state.complete(retry, histogram: histogram, index: index))
        XCTAssertEqual(state.phase, .ready)
    }
    func testPagesSelectionAndSyntheticTargets() async throws {
        let store = try await fixture(); let (scope, histogram, index) = try await values(store)
        var state = FileTypeState(); state.setEnabled(true); state.synchronize(scope, scanState: .completed)
        XCTAssertFalse(state.select(type: "txt", page: 1))
        let request = try XCTUnwrap(state.takeRequest())
        state.complete(request, histogram: histogram, index: index)
        let target = try XCTUnwrap(state.graph?.nodes.first { $0.depth == 1 && $0.synthetic })
        XCTAssertEqual(state.groupTarget(target.id), "txt")
        let oldGeneration = state.generation &- 1
        XCTAssertFalse(state.select(type: "txt", page: 1, generation: oldGeneration))
        XCTAssertEqual(state.selectedType, "")
        state.setEnabled(false, generation: oldGeneration)
        XCTAssertTrue(state.enabled)
        XCTAssertTrue(state.select(type: "txt", page: 0, generation: state.generation))
        state.select(type: "txt", page: Int.max)
        XCTAssertEqual(state.page, 1); XCTAssertEqual(state.graph?.members.count, 5)
        let member = try XCTUnwrap(state.graph?.members.first)
        XCTAssertNil(state.groupTarget(member.id.rawValue))
        state.setEnabled(false); XCTAssertNil(state.graph)
        state.setEnabled(true); XCTAssertEqual(state.page, 1); XCTAssertEqual(state.selectedType, "txt")
        state.select(type: "txt", page: -1)
        XCTAssertEqual(state.page, 0); XCTAssertEqual(state.graph?.members.count, 200)
        state.select(type: "missing", page: 9)
        XCTAssertEqual(state.selectedType, ""); XCTAssertEqual(state.page, 0)
        state.select(type: "txt", page: 1); state.invalidateScope()
        XCTAssertNil(state.graph); XCTAssertEqual(state.selectedType, "")
    }
    func testRevisionAndRepresentationChangesInvalidateCache() async throws {
        let store = try await fixture(); let (scope, histogram, index) = try await values(store)
        var state = FileTypeState(); state.setEnabled(true); state.synchronize(scope, scanState: .completed)
        state.complete(try XCTUnwrap(state.takeRequest()), histogram: histogram, index: index)
        state.select(type: "txt", page: 1)
        _ = await store.markStale()
        let (changed, newHistogram, newIndex) = try await values(store)
        XCTAssertNotEqual(changed.revision, scope.revision)
        state.synchronize(changed, scanState: .stale)
        XCTAssertNil(state.index); XCTAssertNil(state.histogram)
        let request = try XCTUnwrap(state.takeRequest())
        state.complete(request, histogram: newHistogram, index: newIndex)
        XCTAssertEqual(state.page, 1); XCTAssertEqual(state.selectedType, "txt")
        let (mapped, mappedHistogram, mappedIndex) = try await values(store, nodes: [store.rootID])
        state.synchronize(mapped, scanState: .stale)
        let mapRequest = try XCTUnwrap(state.takeRequest())
        XCTAssertFalse(state.complete(request, histogram: newHistogram, index: newIndex))
        XCTAssertTrue(state.complete(mapRequest, histogram: mappedHistogram, index: mappedIndex))
        let duplicateOrder = FileTypeScope(scan: mapped.scan, root: mapped.root, revision: mapped.revision,
            representedNodes: [store.rootID, store.rootID], requiresIndex: true)
        state.synchronize(duplicateOrder, scanState: .stale)
        XCTAssertNil(state.takeRequest())
    }
    func testMismatchedHistogramIndexAndRequiredIndexAreRejected() async throws {
        let store = try await fixture(); let (scope, histogram, index) = try await values(store)
        let other = FileTypeHistogram(scan: scope.scan, revision: scope.revision, root: scope.root,
            totalAllocatedBytes: 0, rows: [], regionMappings: [])
        let wrongRoot = FileTypeHistogram(scan: scope.scan, revision: scope.revision, root: NodeID(rawValue: 1),
            totalAllocatedBytes: histogram.totalAllocatedBytes, rows: histogram.rows, regionMappings: [])
        let wrongRevision = FileTypeHistogram(scan: scope.scan, revision: Revision(rawValue: scope.revision.rawValue + 1), root: scope.root,
            totalAllocatedBytes: histogram.totalAllocatedBytes, rows: histogram.rows, regionMappings: [])
        for (hist, memberIndex) in [(other, Optional(index)), (wrongRoot, Optional(index)), (wrongRevision, Optional(index)), (histogram, nil)] {
            var state = FileTypeState(); state.setEnabled(true); state.synchronize(scope, scanState: .completed)
            XCTAssertTrue(state.complete(try XCTUnwrap(state.takeRequest()), histogram: hist, index: memberIndex))
            XCTAssertEqual(state.phase, .failed); XCTAssertNil(state.graph); XCTAssertNil(state.histogram)
            XCTAssertNotNil(state.error); XCTAssertNil(state.takeRequest())
        }
    }
    func testSummarySelectionToggleRejectsInvalidAndObsoleteInput() async throws {
        let store = try await fixture(count: 2)
        let (scope, histogram, _) = try await values(store, requiresIndex: false)
        var state = FileTypeState()
        state.setEnabled(true)
        state.synchronize(scope, scanState: .completed)
        XCTAssertFalse(state.toggleSelection(type: "txt"))
        state.complete(try XCTUnwrap(state.takeRequest()), histogram: histogram, index: nil)
        XCTAssertTrue(state.toggleSelection(type: "txt", generation: state.generation))
        XCTAssertEqual(state.selectedType, "txt")
        XCTAssertNil(state.graph)
        XCTAssertFalse(state.toggleSelection(type: "missing"))
        XCTAssertFalse(state.toggleSelection(type: "txt", generation: state.generation &- 1))
        XCTAssertEqual(state.selectedType, "txt")
        XCTAssertTrue(state.toggleSelection(type: "txt"))
        XCTAssertEqual(state.selectedType, "")
        state.setEnabled(false)
        XCTAssertFalse(state.toggleSelection(type: "txt"))
    }

    /// A call that changes nothing leaves `version`, and a change advances it:
    /// the macOS app stores its Results state only on a new
    /// version, and the bridge's clients drop snapshots with an older one.
    func testOnlyACallThatChangesTheStateAdvancesItsVersion() async throws {
        let store = try await fixture(); let (scope, histogram, index) = try await values(store)
        var state = FileTypeState()
        func step(_ name: String, changes: Bool, line: UInt = #line, _ call: (inout FileTypeState) -> Void) {
            let before = state.version
            call(&state)
            XCTAssertEqual(state.version != before, changes, name, line: line)
        }
        step("setEnabled unchanged", changes: false) { $0.setEnabled(false) }
        step("setEnabled", changes: true) { $0.setEnabled(true) }
        step("setEnabled again", changes: false) { $0.setEnabled(true) }
        step("synchronize", changes: true) { $0.synchronize(scope, scanState: .completed) }
        step("synchronize again", changes: false) { $0.synchronize(scope, scanState: .completed) }
        let request = try XCTUnwrap(state.takeRequest())
        step("no second request", changes: false) { XCTAssertNil($0.takeRequest()) }
        step("complete", changes: true) { XCTAssertTrue($0.complete(request, histogram: histogram, index: index)) }
        step("select", changes: true) { XCTAssertTrue($0.select(type: "txt", page: 1)) }
        step("select again", changes: false) { XCTAssertTrue($0.select(type: "txt", page: 1)) }
        step("a page past the last, which is the same page", changes: false) {
            XCTAssertTrue($0.select(type: "txt", page: Int.max))
        }
        step("another page", changes: true) { XCTAssertTrue($0.select(type: "txt", page: 0)) }
        step("setWorkspaceEnabled", changes: true) { $0.setWorkspaceEnabled(true) }
        step("emphasize", changes: true) { XCTAssertTrue($0.emphasize(type: "txt", generation: $0.generation)) }
        step("emphasize again", changes: false) { XCTAssertTrue($0.emphasize(type: "txt", generation: $0.generation)) }
        step("clear the emphasis", changes: true) { XCTAssertTrue($0.emphasize(type: nil, generation: $0.generation)) }
        step("clear it again", changes: false) { XCTAssertTrue($0.emphasize(type: nil, generation: $0.generation)) }
        step("setEnabled off", changes: true) { $0.setEnabled(false) }
        step("setEnabled for an obsolete generation", changes: false) {
            $0.setEnabled(true, generation: $0.generation &- 1)
        }
    }

    func testHistogramOnlyConsumerAndEmptyState() async throws {
        for count in [0, 1] {
            let store = try await fixture(count: count); let (scope, histogram, _) = try await values(store, requiresIndex: false)
            var state = FileTypeState(); state.setEnabled(true); state.synchronize(scope, scanState: .completed)
            XCTAssertTrue(state.complete(try XCTUnwrap(state.takeRequest()), histogram: histogram, index: nil))
            XCTAssertEqual(state.phase, count == 0 ? .empty : .ready); XCTAssertNil(state.graph); XCTAssertNil(state.error)
            XCTAssertNil(state.takeRequest())
        }
    }
}
