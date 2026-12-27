import DiskitProductCore
import DiskitLocalization
import Foundation
import XCTest
@testable import DiskitScanner

final class ProductMessageTests: XCTestCase {
    func testMessageRoundTripPreservesLiteralArguments() throws {
        XCTAssertEqual(ProductMessage(.graph_other_files, count: 1).english, "Other file (1)")
        XCTAssertEqual(ProductMessage(.graph_other_files, count: 2).english, "Other files (2)")
        XCTAssertEqual(ProductMessage(.chart_hidden_levels, count: 1).english, "1 additional level undisplayed")
        XCTAssertEqual(ProductMessage(.chart_hidden_levels, count: 2).english, "2 additional levels undisplayed")
        let name = "مرحبا {name} %s.txt"
        let message = ProductMessage(.gathered_confirm_delete_body, arguments: ["name": name])
        XCTAssertEqual(message.english, "Permanently delete “\(name)”? This cannot be undone.")
        let encoded = try JSONEncoder().encode(message)
        XCTAssertEqual(try JSONDecoder().decode(ProductMessage.self, from: encoded), message)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertEqual(object["key"] as? String, "gathered.confirm-delete.body")
        XCTAssertEqual(object["arguments"] as? [String: String], ["name": name])
        let partial = ProductMessage(.operation_partial_move,
            messages: ["detail": ProductMessage(.operation_changed)])
        XCTAssertEqual(partial.english, "Destination committed; source remains: The item changed after preparation. Rescan before trying again.")
        XCTAssertEqual(try JSONDecoder().decode(ProductMessage.self, from: JSONEncoder().encode(partial)), partial)
    }

    // Errors reach people as catalog keys, not Swift case names.
    func testErrorsBecomeKeyedMessages() {
        struct Unkeyed: Error {}
        XCTAssertEqual(ProductMessage(error: QueryError.querySnapshotExpired), ProductMessage(.query_error_result_changed))
        XCTAssertEqual(ProductMessage(error: ScanStartError.authorizationFailure), ProductMessage(.scan_error_access_denied))
        XCTAssertEqual(ProductMessage(error: ScanFatalError.rootLost), ProductMessage(.scan_error_root_lost))
        // A root that could not be opened names the system's error.
        let system = ProductMessage(.error_system_text, arguments: ["detail": "The request is not supported."])
        XCTAssertEqual(ProductMessage(error: ScanStartError.unavailableRootDetail(system)).english,
                       "The selected folder is unavailable: The request is not supported.")
        XCTAssertEqual(ProductMessage(error: Unkeyed()).key, .error_internal)
        XCTAssertEqual(ProductMessage(error: Unkeyed()).arguments["code"], String(describing: Unkeyed()))
        let failed = ProductMessage(.operation_failed, messages: ["detail": ProductMessage(error: QueryError.unknownScan)])
        XCTAssertEqual(failed.english, "Operation failed: The scan is no longer available.")
    }

    func testCountSubstitutesBeforeLiteralArguments() {
        let literal = "{depth} %llu {bytes}"
        let nested = ProductMessage(.gathered_confirm_delete_body, arguments: ["name": literal])
        let message = ProductMessage(.chart_segment_hidden_accessibility, arguments: ["bytes": literal], count: 3,
                                     messages: ["depth": nested])
        XCTAssertEqual(message.english, "\(literal), depth Permanently delete “\(literal)”? This cannot be undone., 3 additional levels undisplayed")
    }

    func testCoordinatorPreservesLocalizedPartialFailureAndCancellation() async {
        let detail = "source {detail} %s remains"
        let partial = ProductMessage(.operation_partial_move, arguments: ["detail": detail])
        let results = await GatheredOperationCoordinator.run([
            GatheredOperationInput(id: NodeID(rawValue: 1)) {
                throw GatheredActionError(partial, partial: true)
            },
            GatheredOperationInput(id: NodeID(rawValue: 2)) {},
            GatheredOperationInput(id: NodeID(rawValue: 3)) { throw CancellationError() },
            GatheredOperationInput(id: NodeID(rawValue: 4)) { XCTFail("cancelled input ran") }
        ]) { _ in }
        XCTAssertEqual(results.map(\.status), ["partial", "succeeded", "cancelled", "cancelled"])
        XCTAssertTrue(results[0].mutated)
        XCTAssertEqual(results[0].localizedMessage, partial)
        XCTAssertEqual(results[0].message, "Destination committed; source remains: \(detail)")
        XCTAssertEqual(results[1].localizedMessage?.key, .operation_completed)
        XCTAssertEqual(results[3].localizedMessage?.key, .operation_cancelled)
    }
}
