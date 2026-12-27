import DiskitProductCore
import DiskitScanner
import XCTest

final class GatheredItemsTests: XCTestCase {
    func testOwnershipOrderAndEligibility() {
        let root = NodeID(rawValue: 0), folder = NodeID(rawValue: 1)
        func item(_ id: UInt32, _ kind: NodeKind, _ ancestry: [NodeID]) -> GatheredItem {
            GatheredItem(id: NodeID(rawValue: id), name: "item", relativeParentPath: "",
                         bytes: 1, kind: kind, ancestry: ancestry)
        }
        let a = item(2, .regularFile, [root, folder, NodeID(rawValue: 2)])
        let b = item(3, .regularFile, [root, NodeID(rawValue: 3)])
        let directory = item(1, .directory, [root, folder])
        var collection = GatheredCollection()
        XCTAssertTrue(collection.toggle(a))
        XCTAssertTrue(collection.toggle(b))
        XCTAssertTrue(collection.toggle(directory))
        XCTAssertEqual(collection.items.map(\.id), [b.id, folder])
        XCTAssertFalse(collection.toggle(a))
        XCTAssertTrue(collection.covers(a.id, ancestry: a.ancestry))
        XCTAssertTrue(collection.toggle(directory))
        XCTAssertTrue(collection.toggle(a))
        XCTAssertEqual(collection.items.map(\.id), [b.id, a.id])
        XCTAssertFalse(collection.toggle(item(4, .symbolicLink, [root])))
        XCTAssertFalse(collection.toggle(item(5, .other, [root])))
        collection.clear()
        XCTAssertTrue(collection.items.isEmpty)
    }

    /// `contains` and `covers` are lookups in sets the collection keeps beside
    /// its items. After every toggle, including a folder replacing
    /// its gathered descendants, every removal and every clear, both answer as
    /// their linear forms over `items` do for each probe: gathered items, a
    /// gathered folder's descendants, and items outside. Fails if either set
    /// falls out of step with the items.
    func testLookupsStayInStepWithItems() {
        let root = NodeID(rawValue: 0)
        func item(_ id: UInt32, _ kind: NodeKind, under parents: [UInt32]) -> GatheredItem {
            GatheredItem(id: NodeID(rawValue: id), name: "item", relativeParentPath: "", bytes: 1, kind: kind,
                         ancestry: [root] + parents.map(NodeID.init(rawValue:)) + [NodeID(rawValue: id)])
        }
        // 1/ holds 2/ (holding file 3 and folder 8/, holding file 9) and file 4;
        // 6/ holds file 7; file 5 sits beside them.
        let outer = item(1, .directory, under: []), inner = item(2, .directory, under: [1])
        let deep = item(3, .regularFile, under: [1, 2]), beside = item(4, .regularFile, under: [1])
        let loose = item(5, .regularFile, under: []), other = item(6, .directory, under: [])
        let otherFile = item(7, .regularFile, under: [6]), innermost = item(8, .directory, under: [1, 2])
        let innermostFile = item(9, .regularFile, under: [1, 2, 8])
        let probes = [outer, inner, deep, beside, loose, other, otherFile, innermost, innermostFile]
        var collection = GatheredCollection()
        func check(_ step: String, _ expected: [GatheredItem]) {
            XCTAssertEqual(collection.items.map(\.id), expected.map(\.id), step)
            for probe in probes {
                XCTAssertEqual(collection.contains(probe.id), collection.items.contains { $0.id == probe.id },
                               "\(step): contains \(probe.id.rawValue)")
                XCTAssertEqual(collection.covers(probe.id, ancestry: probe.ancestry),
                               collection.items.contains {
                                   $0.id == probe.id || ($0.isDirectory && probe.ancestry.contains($0.id))
                               }, "\(step): covers \(probe.id.rawValue)")
            }
        }
        for value in [deep, loose, innermost, beside, otherFile] { XCTAssertTrue(collection.toggle(value)) }
        check("gathered", [deep, loose, innermost, beside, otherFile])
        XCTAssertFalse(collection.toggle(innermostFile))
        check("covered item refused", [deep, loose, innermost, beside, otherFile])
        XCTAssertTrue(collection.toggle(inner))
        check("folder replaces a file and a folder", [loose, beside, otherFile, inner])
        XCTAssertTrue(collection.toggle(outer))
        check("folder replaces a folder and a file", [loose, otherFile, outer])
        collection.remove(outer.id)
        check("folder removed", [loose, otherFile])
        collection.remove(outer.id)
        check("absent item removed", [loose, otherFile])
        XCTAssertTrue(collection.toggle(innermost))
        XCTAssertTrue(collection.toggle(other))
        check("folder replaces a file", [loose, innermost, other])
        XCTAssertTrue(collection.toggle(innermost))
        check("folder toggled out", [loose, other])
        XCTAssertTrue(collection.toggle(innermost))
        collection.clear()
        check("cleared", [])
        XCTAssertTrue(collection.toggle(innermostFile))
        check("gathered after clear", [innermostFile])
    }

    func testCoordinatorRetainsOrderedFailuresAndCancellation() async {
        let inputs = [
            GatheredOperationInput(id: NodeID(rawValue: 1)) { throw GatheredActionError("changed") },
            GatheredOperationInput(id: NodeID(rawValue: 2)) {},
            GatheredOperationInput(id: NodeID(rawValue: 3)) { throw GatheredActionError("source retained", partial: true) },
            GatheredOperationInput(id: NodeID(rawValue: 4)) { throw GatheredActionError("skip", skipped: true) },
            GatheredOperationInput(id: NodeID(rawValue: 5)) { throw CancellationError() },
            GatheredOperationInput(id: NodeID(rawValue: 6)) { XCTFail("must not run after cancellation") }
        ]
        let results = await GatheredOperationCoordinator.run(inputs) { _ in }
        XCTAssertEqual(results.map(\.id.rawValue), [1, 2, 3, 4, 5, 6])
        XCTAssertEqual(results.map(\.status), ["failed", "succeeded", "partial", "skipped", "cancelled", "cancelled"])
    }
}
