import XCTest
import DiskitScanner
@testable import DiskitProductCore

final class TreemapWorkspaceGeometryTests: XCTestCase {
    private func id(_ value: UInt32) -> NodeID { NodeID(rawValue: value) }
    private func item(_ value: UInt32, _ parent: UInt32?, _ bytes: UInt64, _ path: [UInt32],
                      directory: Bool = false, hidden: Int = 0, aggregate: Int = 0) -> VisualizationItem {
        VisualizationItem(node: PresentedNode(id: id(value), parent: parent.map(id),
            name: value == 0 ? "/" : "<مرحبا & 同名>.txt", kind: directory ? .directory : .regularFile,
            bytes: bytes, depth: path.count - 1, hiddenDescendantDepth: hidden), branch: 0,
            ancestry: path.map(id), aggregateMemberCount: aggregate)
    }
    func testSyntheticDetailsDoNotInventPathsForAggregatesOrRealDirectories() {
        let aggregate = item(9, 0, 73, [0, 9], aggregate: 5)
        let details = ChartItemDetails.synthetic(item: aggregate, graph: nil)
        XCTAssertEqual(details?.bytes, 73)
        XCTAssertEqual(details?.disclosureKey, "workspace.detail-aggregate")
        XCTAssertNil(ChartItemDetails.synthetic(item: item(0, nil, 100, [0], directory: true), graph: nil))
    }
    private func fixture() -> [VisualizationItem] {
        [item(0, nil, 1000, [0], directory: true),
         item(1, 0, 800, [0,1], directory: true),
         item(2, 1, 600, [0,1,2], directory: true),
         item(3, 2, 600, [0,1,2,3]), item(4, 1, 200, [0,1,4]), item(5, 0, 200, [0,5])]
    }
    private func layout(_ items: [VisualizationItem], width: Double = 800, height: Double = 600) -> HierarchyLayout {
        HierarchyLayout(items: items, treemap: true, width: width, height: height)
    }
    private func measurements(_ items: [VisualizationItem]) -> [TreemapLabelMeasurement] {
        items.map { .init(id: $0.id, width: 100, height: 20) }
    }
    func testReferenceSelectionProgressionDoesNotChangeGeometryOrLabels() throws {
        let items = fixture(), layout = layout(items)
        let geometry = try XCTUnwrap(layout.treemapWorkspace)
        let labels = geometry.labels(measurements: measurements(items))
        let bounds = layout.regions.map(\.bounds)
        let progression = try [0, 1, 2].map { try XCTUnwrap(geometry.selection(id(UInt32($0))).bounds) }
        XCTAssertGreaterThan(progression[0].width * progression[0].height, progression[1].width * progression[1].height)
        XCTAssertGreaterThan(progression[1].width * progression[1].height, progression[2].width * progression[2].height)
        var previous = ProductRect(x: 0, y: 0, width: 800, height: 600)
        for value: UInt32 in [0,1,2,3,2,1,0] {
            let selection = geometry.selection(id(value))
            XCTAssertEqual(selection.representation, .exact)
            XCTAssertEqual(selection.represented, id(value))
            let rect = try XCTUnwrap(selection.bounds)
            if value <= 3 && previous.width * previous.height >= rect.width * rect.height {
                XCTAssertGreaterThanOrEqual(rect.minX, previous.minX)
                XCTAssertGreaterThanOrEqual(rect.minY, previous.minY)
                XCTAssertLessThanOrEqual(rect.maxX, previous.maxX)
                XCTAssertLessThanOrEqual(rect.maxY, previous.maxY)
            }
            if value == 0 { XCTAssertEqual(rect, ProductRect(x: 0, y: 0, width: 800, height: 600)) }
            previous = rect
            XCTAssertEqual(geometry.selection(id(value)), selection)
        }
        XCTAssertEqual(layout.regions.map(\.bounds), bounds)
        XCTAssertEqual(geometry.labels(measurements: measurements(items).reversed()), labels)
        XCTAssertEqual(self.layout(items.reversed()).regions.map(\.bounds), bounds)
    }
    func testNestedLabelsAreDisjointAndAlwaysHitTheirNamedIdentity() throws {
        let items = fixture(), geometry = try XCTUnwrap(layout(items).treemapWorkspace)
        let labels = geometry.labels(measurements: measurements(items))
        XCTAssertEqual(Set(labels.map(\.id)), Set(items.map(\.id)))
        for (index, label) in labels.enumerated() {
            XCTAssertEqual(geometry.hitTest(x: label.bounds.midX, y: label.bounds.midY, labels: labels), label.id)
            let container = try XCTUnwrap(geometry.selection(label.id).bounds)
            XCTAssertGreaterThanOrEqual(label.bounds.minX, container.minX)
            XCTAssertGreaterThanOrEqual(label.bounds.minY, container.minY)
            XCTAssertLessThanOrEqual(label.bounds.maxX, container.maxX)
            XCTAssertLessThanOrEqual(label.bounds.maxY, container.maxY)
            for other in labels.dropFirst(index + 1) {
                XCTAssertFalse(label.bounds.minX < other.bounds.maxX && label.bounds.maxX > other.bounds.minX
                    && label.bounds.minY < other.bounds.maxY && label.bounds.maxY > other.bounds.minY)
            }
        }
        // Coincident root/ancestor/leaf geometry still gives each line its own target.
        let chain = [item(0, nil, 100, [0], directory: true), item(1, 0, 100, [0,1], directory: true),
            item(2, 1, 100, [0,1,2], directory: true), item(3, 2, 100, [0,1,2,3])]
        let chainGeometry = try XCTUnwrap(layout(chain).treemapWorkspace)
        let chainLabels = chainGeometry.labels(measurements: measurements(chain))
        XCTAssertEqual(chainLabels.count, 4)
        for label in chainLabels {
            XCTAssertEqual(chainGeometry.hitTest(x: label.bounds.midX, y: label.bounds.midY, labels: chainLabels), label.id)
        }
        XCTAssertEqual(chainGeometry.hitTest(x: 1, y: 300, labels: []), id(2))
        XCTAssertEqual(chainGeometry.hitTest(x: 20, y: 10, labels: []), id(3)) // no phantom header
    }
    func testInvalidUnfittableDuplicateMeasurementsAndResize() throws {
        let items = fixture(), geometry = try XCTUnwrap(layout(items).treemapWorkspace)
        for measurement in [TreemapLabelMeasurement(id: id(0), width: .nan, height: 20),
                            .init(id: id(0), width: 10, height: .infinity),
                            .init(id: id(0), width: -1, height: 20),
                            .init(id: id(0), width: 10000, height: 20),
                            .init(id: id(99), width: 10, height: 20)] {
            XCTAssertTrue(geometry.labels(measurements: [measurement]).isEmpty)
        }
        XCTAssertTrue(geometry.labels(measurements: [measurements(items)[0], measurements(items)[0]]).isEmpty)
        let small = try XCTUnwrap(layout(items, width: 40, height: 30).treemapWorkspace)
        XCTAssertTrue(small.labels(measurements: measurements(items)).isEmpty)
        XCTAssertFalse(geometry.labels(measurements: measurements(items)).isEmpty)
        for (x, y) in [(Double.nan, 0.0), (0, Double.infinity), (-1, 0), (800, 1), (0, 600)] {
            XCTAssertNil(geometry.hitTest(x: x, y: y, labels: []))
        }
    }
    func testTinyOmittedAndDepthLimitedSelectionsDiscloseContainingRegion() throws {
        let items = [item(0, nil, 1000000, [0], directory: true),
            item(1, 0, 1000000, [0,1], directory: true),
            item(2, 1, 999999, [0,1,2], directory: true, hidden: 4), item(3, 1, 1, [0,1,3])]
        let geometry = try XCTUnwrap(layout(items).treemapWorkspace)
        let tiny = geometry.selection(id(3))
        XCTAssertEqual(tiny.representation, .containingAncestor)
        XCTAssertEqual(tiny.represented, id(1))
        let hidden = geometry.selection(id(9), ancestry: [0,1,2,9].map(id))
        XCTAssertEqual(hidden.representation, .containingAncestor)
        XCTAssertEqual(hidden.represented, id(2))
        XCTAssertEqual(hidden.bounds, geometry.selection(id(2)).bounds)
        XCTAssertEqual(geometry.selection(id(9)).representation, .unrepresented)
        for path: [UInt32] in [[8,1,9], [0,1,8], [0,1,1,9]] {
            XCTAssertNil(geometry.selection(id(9), ancestry: path.map(id)).bounds)
        }
        // A synthetic block has its own identity; missing members select a real
        // containing directory, never masquerade as the aggregate itself.
        let grouped = [item(0, nil, 100, [0], directory: true), item(8, 0, 100, [0,8], aggregate: 5)]
        let aggregate = try XCTUnwrap(layout(grouped).treemapWorkspace)
        XCTAssertEqual(aggregate.selection(id(8)).representation, .exact)
        XCTAssertEqual(aggregate.selection(id(9), ancestry: [0,9].map(id)).represented, id(0))
    }
    func testRootOnlyAndSunburstIsolation() throws {
        let root = [item(0, nil, 0, [0], directory: true)]
        let geometry = try XCTUnwrap(layout(root).treemapWorkspace)
        XCTAssertEqual(geometry.selection(id(0)).representation, .exact)
        XCTAssertEqual(geometry.hitTest(x: 1, y: 300, labels: []), id(0))
        XCTAssertNil(geometry.hitTest(x: 400, y: 300, labels: []))
        let labels = geometry.labels(measurements: measurements(root))
        XCTAssertEqual(labels.count, 1)
        XCTAssertEqual(geometry.hitTest(x: 20, y: 10, labels: labels), id(0))
        XCTAssertNil(HierarchyLayout(items: fixture(), treemap: false, width: 800, height: 600).treemapWorkspace)
        XCTAssertNil(layout(root, width: 0).treemapWorkspace)
        XCTAssertNil(layout([]).treemapWorkspace)
    }
    func testDenseLabelOutputIsBoundedAndDeterministic() throws {
        let items = [item(0, nil, 1000, [0], directory: true)]
            + (1...1000).map { item(UInt32($0), 0, 1, [0, UInt32($0)]) }
        let geometry = try XCTUnwrap(layout(items, width: 10000, height: 10000).treemapWorkspace)
        let labels = geometry.labels(measurements: measurements(items))
        XCTAssertEqual(labels.count, TreemapWorkspaceGeometry.maximumLabels)
        XCTAssertEqual(labels, geometry.labels(measurements: measurements(items).reversed()))
    }
}
