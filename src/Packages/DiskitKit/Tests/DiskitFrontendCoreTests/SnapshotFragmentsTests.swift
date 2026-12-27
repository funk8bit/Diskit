import Foundation
import XCTest
@testable import DiskitFrontendCore

final class SnapshotFragmentsTests: XCTestCase {
    private struct Item: Codable, Equatable {
        var id: UInt32
        var name: String
        var ancestry: [UInt32]
        var parent: UInt32?
    }

    private struct Nested: Codable {
        var scan: String
        var regions: [Item]
    }

    private struct Snapshot: Codable {
        var state: String
        var visualization: [Item]
        var nested: Nested?
        var labels: [String: [Int]]
        var tail: Double
    }

    private static let hostileNames = [
        #""visualization":[]"#, #"\"regions\":[]"#, "back\\slash\\", "quote\"", "/slash/",
        "<مرحبا>", "emoji 🗂", "tab\tnew\nline", "\u{0001}", ""
    ]

    private func items(_ count: Int) -> [Item] {
        (0..<count).map { index in
            Item(id: UInt32(index), name: Self.hostileNames[index % Self.hostileNames.count],
                 ancestry: Array(UInt32(0)...UInt32(index % 4)), parent: index == 0 ? nil : 0)
        }
    }

    private func encoder(sorted: Bool) -> JSONEncoder {
        let encoder = JSONEncoder()
        // Key order is otherwise unspecified, for whole and spliced encodings alike.
        if sorted { encoder.outputFormatting = [.sortedKeys] }
        return encoder
    }

    /// Splices into `buffer`, reused across calls as the session reuses its
    /// output: its earlier, possibly longer, contents must not show through.
    private func spliced(_ snapshot: Snapshot, cache: inout EncodedFragment<[Item]>,
                         regions: inout EncodedFragment<[Item]>, buffer: inout Data,
                         sorted: Bool = true) throws -> Data? {
        let json = encoder(sorted: sorted)
        var rest = snapshot
        var fragments = [("visualization", try cache.encoded(snapshot.visualization, with: json))]
        rest.visualization = []
        if var nested = rest.nested {
            fragments.append(("regions", try regions.encoded(nested.regions, with: json)))
            nested.regions = []
            rest.nested = nested
        }
        buffer.replaceSubrange(buffer.startIndex..<buffer.endIndex, with: try json.encode(rest))
        for (key, fragment) in fragments {
            guard JSONFragments.splice(&buffer, member: JSONFragments.member(key), fragment: fragment) else { return nil }
        }
        return buffer
    }

    func testSplicedEncodingMatchesWholeEncodingAcrossChanges() throws {
        var cache = EncodedFragment<[Item]>()
        var regions = EncodedFragment<[Item]>()
        var unsortedCache = EncodedFragment<[Item]>()
        var unsortedRegions = EncodedFragment<[Item]>()
        var buffer = Data()
        var unsortedBuffer = Data()
        var snapshot = Snapshot(state: #"stale "visualization":[] \"#, visualization: items(57),
            nested: Nested(scan: "9007199254740993", regions: items(13)), labels: ["a": [1]], tail: 0.1)
        for step in 0..<6 {
            switch step {
            case 1: snapshot.state = "complete" // unchanged arrays reuse their bytes
            case 2: snapshot.visualization[3].name = "renamed"
            case 3: snapshot.nested?.regions.removeLast()
            case 4: snapshot.nested = nil
            case 5: snapshot.visualization = []
            default: break
            }
            let expected = try encoder(sorted: true).encode(snapshot)
            let actual = try XCTUnwrap(try spliced(snapshot, cache: &cache, regions: &regions, buffer: &buffer),
                                       "step \(step)")
            XCTAssertEqual(actual, expected, "step \(step)")
            // With the default encoder, the same members and values.
            let whole = try JSONSerialization.jsonObject(with: JSONEncoder().encode(snapshot)) as? NSDictionary
            let parts = try XCTUnwrap(try spliced(snapshot, cache: &unsortedCache, regions: &unsortedRegions,
                buffer: &unsortedBuffer, sorted: false), "step \(step)")
            XCTAssertEqual(try JSONSerialization.jsonObject(with: parts) as? NSDictionary, whole, "step \(step)")
        }
    }

    func testAmbiguousMemberFallsBack() throws {
        var cache = EncodedFragment<[Item]>()
        var regions = EncodedFragment<[Item]>()
        var buffer = Data()
        // A dictionary key with the member's text makes the splice point
        // ambiguous; the caller must encode the whole value instead.
        let snapshot = Snapshot(state: "complete", visualization: items(5), nested: nil,
            labels: ["visualization": []], tail: 1)
        XCTAssertNil(try spliced(snapshot, cache: &cache, regions: &regions, buffer: &buffer))
        // A refused splice leaves the buffer as it was.
        let absent = Data(#"{"a":1}"#.utf8)
        var unspliced = absent
        XCTAssertFalse(JSONFragments.splice(&unspliced, member: JSONFragments.member("visualization"),
                                            fragment: Data("[]".utf8)))
        XCTAssertEqual(unspliced, absent)
        let ambiguous = Data(#"{"visualization":[],"labels":{"visualization":[]}}"#.utf8)
        unspliced = ambiguous
        XCTAssertFalse(JSONFragments.splice(&unspliced, member: JSONFragments.member("visualization"),
                                            fragment: Data("[1]".utf8)))
        XCTAssertEqual(unspliced, ambiguous)
    }
}
