import XCTest
import DiskitProductCore

final class RefreshSchedulerTests: XCTestCase {
    func testQueuedRequestsCoalesceAndRunningRequestsGetOneFollowup() throws {
        var state = RefreshScheduler(policy: .linux)
        let first = try XCTUnwrap(state.request(.progress(nodes: 1)))
        XCTAssertEqual(first.delay, .zero)
        for n in 2...20 { XCTAssertNil(state.request(.progress(nodes: UInt64(n)))) }
        XCTAssertTrue(state.begin(first)); XCTAssertFalse(state.begin(first))
        for n in 21...40 { XCTAssertNil(state.request(.progress(nodes: UInt64(n)))) }
        let next = try XCTUnwrap(state.complete(first))
        XCTAssertNotEqual(first, next); XCTAssertFalse(state.accepts(first))
        XCTAssertTrue(state.begin(next)); XCTAssertNil(state.complete(next))
        XCTAssertNil(state.complete(next))
    }
    func testImmediatePromotesTimerAndCannotBeDemoted() throws {
        var state = RefreshScheduler(policy: .macOS)
        let delayed = try XCTUnwrap(state.request(.progress(nodes: 100)))
        XCTAssertEqual(delayed.delay, .milliseconds(600))
        let terminal = try XCTUnwrap(state.request(.immediate))
        XCTAssertEqual(terminal.delay, .zero); XCTAssertFalse(state.begin(delayed))
        XCTAssertTrue(state.begin(terminal))
        XCTAssertNil(state.request(.immediate))
        XCTAssertNil(state.request(.progress(nodes: 101)))
        XCTAssertNil(state.request(.progress(nodes: 200_000)))
        XCTAssertTrue(state.accepts(terminal)); XCTAssertFalse(state.paused)
        let followup = try XCTUnwrap(state.complete(terminal))
        XCTAssertEqual(followup.delay, .zero)
        XCTAssertTrue(state.begin(followup)); XCTAssertNil(state.complete(followup))
    }
    func testPauseBoundaryAndTerminalRecovery() throws {
        var state = RefreshScheduler(policy: .macOS)
        let limit = try XCTUnwrap(state.request(.progress(nodes: 100_000)))
        XCTAssertTrue(state.begin(limit))
        XCTAssertNil(state.request(.progress(nodes: 100_001)))
        XCTAssertTrue(state.paused); XCTAssertFalse(state.accepts(limit))
        XCTAssertNil(state.complete(limit))
        XCTAssertNil(state.request(.progress(nodes: 200_000)))
        let terminal = try XCTUnwrap(state.request(.immediate))
        XCTAssertFalse(state.paused); XCTAssertEqual(terminal.delay, .zero)
        XCTAssertTrue(state.begin(terminal)); XCTAssertNil(state.complete(terminal))
    }
    func testResetRejectsLateWorkAndSameScopeReentry() throws {
        var state = RefreshScheduler(policy: .linux)
        let first = try XCTUnwrap(state.request(.immediate))
        XCTAssertTrue(state.begin(first)); XCTAssertNil(state.request(.immediate))
        state.reset()
        let replacement = try XCTUnwrap(state.request(.immediate))
        XCTAssertNil(state.complete(first)); XCTAssertFalse(state.begin(first))
        XCTAssertTrue(state.accepts(replacement)); XCTAssertTrue(state.begin(replacement))
        XCTAssertNil(state.complete(replacement))
    }
    func testLinuxProfileHasNoProgressivePauseAndKeepsFileTypeDelay() throws {
        var state = RefreshScheduler(policy: .linux)
        let ticket = try XCTUnwrap(state.request(.progress(nodes: .max)))
        XCTAssertFalse(state.paused); XCTAssertEqual(ticket.delay, .zero)
        XCTAssertEqual(state.policy.fileTypeDelay, .milliseconds(75))
        let negative = RefreshPolicy(progressDelay: .seconds(-1), progressiveNodeLimit: nil,
                                     fileTypeDelay: .seconds(-1))
        XCTAssertEqual(negative.progressDelay, .zero); XCTAssertEqual(negative.fileTypeDelay, .zero)
    }
}
