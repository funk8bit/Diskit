import XCTest
import DiskitScanner
@testable import DiskitProductCore

final class HierarchyLayoutTests: XCTestCase {
    private func chain() -> [VisualizationItem] {
        (0...12).map { depth in
            VisualizationItem(node: PresentedNode(id: NodeID(rawValue: UInt32(depth)),
                parent: depth == 0 ? nil : NodeID(rawValue: UInt32(depth - 1)), name: "Level \(depth)",
                kind: depth == 12 ? .regularFile : .directory, bytes: 100, depth: depth),
                branch: 0, ancestry: (0...depth).map { NodeID(rawValue: UInt32($0)) })
        }
    }
    func testSunburstDepthBoundaryAndTreemapRetainsDeepLeaf() throws {
        let items = chain()
        let sunburst = HierarchyLayout(items: items, treemap: false, width: 800, height: 600)
        XCTAssertEqual(sunburst.regions.count, 8)
        let boundary = try XCTUnwrap(sunburst.regions.last)
        XCTAssertEqual(boundary.item.id.rawValue, 8)
        XCTAssertEqual(boundary.item.node.hiddenDescendantDepth, 4)
        let middle = boundary.start + boundary.sweep / 2
        let radius = (boundary.inner + boundary.outer) / 2
        XCTAssertEqual(sunburst.hitTest(x: 400 + cos(middle) * radius,
                                       y: 300 + sin(middle) * radius)?.rawValue, 8)
        XCTAssertNil(sunburst.hitTest(x: 400, y: 300))
        let treemap = HierarchyLayout(items: items, treemap: true, width: 800, height: 600)
        XCTAssertEqual(treemap.regions.filter { !$0.container }.count, 1)
        XCTAssertEqual(treemap.hitTest(x: 400, y: 300)?.rawValue, 12)
        XCTAssertEqual(treemap.hitTest(x: 1, y: 300)?.rawValue, 11)
    }
    func testInvalidViewportAndEmptyInput() {
        for width in [Double.nan, .infinity, -1, 0] {
            XCTAssertTrue(HierarchyLayout(items: chain(), treemap: true, width: width, height: 100).regions.isEmpty)
        }
        XCTAssertTrue(HierarchyLayout(items: [], treemap: false, width: 100, height: 100).regions.isEmpty)
    }
    func testSunburstCenterUsesRingBoundaryIncludingEmptyRoot() throws {
        for (width, height) in [(800.0, 600.0), (240.0, 100.0), (120.0, 480.0)] {
            let layout = HierarchyLayout(items: chain(), treemap: false, width: width, height: height)
            let circle = try XCTUnwrap(layout.sunburstCenter)
            XCTAssertEqual(circle.center.x, width / 2)
            XCTAssertEqual(circle.center.y, height / 2)
            XCTAssertEqual(circle.radius, try XCTUnwrap(layout.regions.map(\.inner).min()))
            XCTAssertNil(layout.hitTest(x: circle.center.x, y: circle.center.y))
            let empty = HierarchyLayout(items: Array(chain().prefix(1)), treemap: false, width: width, height: height)
            XCTAssertTrue(empty.regions.isEmpty)
            XCTAssertEqual(empty.sunburstCenter?.radius, circle.radius)
            XCTAssertNil(HierarchyLayout(items: chain(), treemap: true, width: width, height: height).sunburstCenter)
        }
        XCTAssertNil(HierarchyLayout(items: [], treemap: false, width: 100, height: 100).sunburstCenter)
        for width in [Double.nan, .infinity, -1, 0] {
            XCTAssertNil(HierarchyLayout(items: chain(), treemap: false, width: width, height: 100).sunburstCenter)
        }
    }
    func testSunburstUsesAvailableSpaceWithBoundedContinuationGutter() throws {
        for (width, height) in [(1002.0, 864.0), (600.0, 900.0), (120.0, 100.0)] {
            let layout = HierarchyLayout(items: chain(), treemap: false, width: width, height: height)
            let outer = try XCTUnwrap(layout.regions.map(\.outer).max())
            let gutter = min(width, height) / 2 - outer
            XCTAssertGreaterThanOrEqual(gutter, 4.4) // thickest continuation cue fits
            XCTAssertLessThanOrEqual(gutter, 12.0001)
            if min(width, height) > 240 {
                XCTAssertGreaterThan(outer, min(width, height) * 0.45)
            }
            let region = try XCTUnwrap(layout.regions.last)
            let angle = region.start + region.sweep / 2
            let radius = (region.inner + region.outer) / 2
            XCTAssertEqual(layout.hitTest(x: width / 2 + cos(angle) * radius,
                y: height / 2 + sin(angle) * radius), region.item.id)
        }
    }
    func testSunburstPreservesSiblingAndDescendantAngles() throws {
        let input: [(UInt32, UInt32?, UInt64, Int)] = [(0,nil,100,0),(1,0,75,1),(2,0,25,1),(3,1,75,2)]
        let items = input.map { id, parent, bytes, depth in
            VisualizationItem(node: PresentedNode(id: NodeID(rawValue:id), parent:parent.map(NodeID.init(rawValue:)),
                name:"item", kind: .directory, bytes: bytes, depth: depth), branch: 0,
                ancestry: id == 0 ? [NodeID(rawValue:0)] : [NodeID(rawValue:0),NodeID(rawValue:id)])
        }
        let result = HierarchyLayout(items: items, treemap: false, width: 800, height: 600)
        let large = try XCTUnwrap(result.regions.first { $0.item.id.rawValue == 1 })
        let child = try XCTUnwrap(result.regions.first { $0.item.id.rawValue == 3 })
        XCTAssertEqual(large.sweep, .pi * 1.5, accuracy: 0.0001)
        XCTAssertEqual(child.start, large.start)
        XCTAssertEqual(child.sweep, large.sweep)
        XCTAssertGreaterThan(child.inner, large.inner)
    }
    func testTreemapPreferenceCannotOverrideSunburstBranchAndDepthColors() throws {
        let rows: [(UInt32, UInt32?, UInt64, Int, Int)] = [
            (0,nil,100,0,0), (1,0,60,1,0), (2,0,40,1,1), (3,1,60,2,0)
        ]
        let items = rows.map { id, parent, bytes, depth, branch in
            VisualizationItem(node: PresentedNode(id: NodeID(rawValue: id),
                parent: parent.map(NodeID.init(rawValue:)), name: "folder", kind: .directory,
                bytes: bytes, depth: depth), branch: branch,
                ancestry: (id == 3 ? [0,1,3] : id == 0 ? [0] : [0,id]).map(NodeID.init(rawValue:)))
        }
        let sunburst = HierarchyLayout(items: items, treemap: false, width: 800, height: 600)
        let first = try XCTUnwrap(sunburst.regions.first { $0.item.id.rawValue == 1 })
        let sibling = try XCTUnwrap(sunburst.regions.first { $0.item.id.rawValue == 2 })
        let child = try XCTUnwrap(sunburst.regions.first { $0.item.id.rawValue == 3 })
        XCTAssertNotEqual(first.resolvedColor(fileTypes: true), sibling.resolvedColor(fileTypes: true))
        XCTAssertNotEqual(first.resolvedColor(fileTypes: true), child.resolvedColor(fileTypes: true))
        for region in sunburst.regions {
            XCTAssertEqual(region.resolvedColor(fileTypes: true), region.resolvedColor(fileTypes: false))
        }
        let treemap = HierarchyLayout(items: items, treemap: true, width: 800, height: 600)
        XCTAssertTrue(treemap.regions.contains { $0.resolvedColor(fileTypes: true) != $0.resolvedColor(fileTypes: false) })
    }

}
