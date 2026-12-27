import XCTest
import DiskitScanner
@testable import DiskitProductCore

// Ported macOS acceptance fixtures; expectations are retained, not regenerated
// from the former GTK strip implementation. Mac originals stay until migration.
private func makeVisualizationItems(_ nodes: [PresentedNode]) -> [VisualizationItem] {
    guard let root = nodes.first else { return [] }
    let children = Dictionary(grouping: nodes.dropFirst(), by: \.parent)
    var result = [VisualizationItem(node: root, branch: -1, ancestry: [root.id])]
    func append(_ node: PresentedNode, branch: Int, ancestry: [NodeID]) {
        let path = ancestry + [node.id]
        result.append(VisualizationItem(node: node, branch: branch, ancestry: path))
        for child in children[node.id] ?? [] { append(child, branch: branch, ancestry: path) }
    }
    for (branch, child) in (children[root.id] ?? []).enumerated() {
        append(child, branch: branch, ancestry: [root.id])
    }
    return result
}
final class HierarchyPresentationTests: XCTestCase {
    func testSunburstDepthPolicyKeepsFiveLevelsAndScalesForMeaningfulDeeperNodes() {
        func chain(weights: [UInt64]) -> [VisualizationItem] {
            let nodes = weights.enumerated().map { offset, weight in
                PresentedNode(
                    id: NodeID(rawValue: UInt32(offset)),
                    parent: offset == 0 ? nil : NodeID(rawValue: UInt32(offset - 1)),
                    name: "Level \(offset)",
                    kind: .directory,
                    bytes: weight,
                    depth: offset
                )
            }
            return makeVisualizationItems(nodes)
        }

        XCTAssertEqual(
            SunburstDepthPolicy.maximumDepth(in: chain(weights: [10_000, 9_000, 8_000, 7_000, 6_000, 5_000])),
            5
        )
        XCTAssertEqual(
            SunburstDepthPolicy.maximumDepth(in: chain(weights: [10_000, 9_000, 8_000, 7_000, 6_000, 5_000, 60, 55])),
            7
        )
        XCTAssertEqual(
            SunburstDepthPolicy.maximumDepth(in: chain(weights: [10_000, 9_000, 8_000, 7_000, 6_000, 5_000, 40, 40])),
            5
        )
    }

    func testTreemapLayoutConservesWeightAndContainsDescendants() {
        let root = PresentedNode(id: NodeID(rawValue: 0), parent: nil, name: "Root", kind: .directory, bytes: 100, depth: 0)
        let folder = PresentedNode(id: NodeID(rawValue: 1), parent: root.id, name: "Folder", kind: .directory, bytes: 60, depth: 1)
        let sibling = PresentedNode(id: NodeID(rawValue: 2), parent: root.id, name: "Sibling", kind: .regularFile, bytes: 40, depth: 1)
        let child = PresentedNode(id: NodeID(rawValue: 3), parent: folder.id, name: "Child", kind: .regularFile, bytes: 30, depth: 2)
        let items = makeVisualizationItems([root, folder, sibling, child])

        let result = TreemapLayout.make(
            items: items,
            in: ProductRect(x: 0, y: 0, width: 100, height: 100),
            minimumBlockSize: 1,
            revision: Revision(rawValue: 7)
        )
        let folderContainer = try! XCTUnwrap(result.containers.first { $0.id == folder.id })
        let siblingBlock = try! XCTUnwrap(result.blocks.first { $0.id == sibling.id })
        let childBlock = try! XCTUnwrap(result.blocks.first { $0.id == child.id })
        let area: (ProductRect) -> Double = { $0.width * $0.height }

        XCTAssertEqual(result.revision, Revision(rawValue: 7))
        XCTAssertNil(result.blocks.first { $0.id == folder.id })
        XCTAssertEqual(folderContainer.name, "Folder")
        XCTAssertEqual(area(folderContainer.rect), 6_000, accuracy: 0.001)
        XCTAssertEqual(area(siblingBlock.rect), 4_000, accuracy: 0.001)
        XCTAssertEqual(
            area(folderContainer.rect) + area(siblingBlock.rect),
            10_000,
            accuracy: 0.001
        )
        XCTAssertEqual(area(childBlock.rect), 3_000, accuracy: 0.001)
        XCTAssertGreaterThanOrEqual(childBlock.rect.minX, folderContainer.rect.minX)
        XCTAssertGreaterThanOrEqual(childBlock.rect.minY, folderContainer.rect.minY)
        XCTAssertLessThanOrEqual(childBlock.rect.maxX, folderContainer.rect.maxX)
        XCTAssertLessThanOrEqual(childBlock.rect.maxY, folderContainer.rect.maxY)
        XCTAssertEqual(
            TreemapLayout.hitTestContainerBorder(
                ProductPoint(x: folderContainer.rect.minX + 1, y: folderContainer.rect.midY),
                in: result
            )?.id,
            folder.id
        )
        XCTAssertEqual(
            TreemapLayout.hitTestContainerBorder(
                ProductPoint(x: folderContainer.rect.midX, y: folderContainer.rect.minY + 10),
                in: result
            )?.id,
            folder.id
        )
        XCTAssertNil(TreemapLayout.hitTestContainerBorder(
            ProductPoint(x: folderContainer.rect.midX, y: folderContainer.rect.midY),
            in: result
        ))
    }

    func testTreemapSquarifierUsesTheShortSideForPlacement() {
        let root = PresentedNode(id: NodeID(rawValue: 0), parent: nil, name: "Root", kind: .directory, bytes: 100, depth: 0)
        let weights: [UInt64] = [85, 5, 5, 5]
        let children = weights.enumerated().map { offset, weight in
            PresentedNode(
                id: NodeID(rawValue: UInt32(offset + 1)),
                parent: root.id,
                name: "File \(offset)",
                kind: .regularFile,
                bytes: weight,
                depth: 1
            )
        }
        let result = TreemapLayout.make(
            items: makeVisualizationItems([root] + children),
            in: ProductRect(x: 0, y: 0, width: 400, height: 200),
            minimumBlockSize: 1,
            revision: Revision(rawValue: 71)
        )
        let largest = try! XCTUnwrap(result.blocks.first { $0.id == children[0].id })
        let aspect = max(largest.rect.width / largest.rect.height,
                         largest.rect.height / largest.rect.width)

        XCTAssertEqual(largest.rect.width * largest.rect.height, 68_000, accuracy: 0.001)
        XCTAssertLessThan(aspect, 2)
        XCTAssertEqual(largest.rect.height, 200, accuracy: 0.001)
    }

    func testTreemapColorsDeferThroughSingleChildPathToFirstMeaningfulSplit() {
        let root = PresentedNode(id: NodeID(rawValue: 0), parent: nil, name: "Root", kind: .directory, bytes: 100, depth: 0)
        let wrapper = PresentedNode(id: NodeID(rawValue: 1), parent: root.id, name: "data", kind: .directory, bytes: 100, depth: 1)
        let firstFolder = PresentedNode(id: NodeID(rawValue: 2), parent: wrapper.id, name: "zim", kind: .directory, bytes: 60, depth: 2)
        let secondFolder = PresentedNode(id: NodeID(rawValue: 3), parent: wrapper.id, name: "EVO-X2", kind: .directory, bytes: 40, depth: 2)
        let firstFile = PresentedNode(id: NodeID(rawValue: 4), parent: firstFolder.id, name: "archive.zim", kind: .regularFile, bytes: 60, depth: 3)
        let secondFile = PresentedNode(id: NodeID(rawValue: 5), parent: secondFolder.id, name: "image.iso", kind: .regularFile, bytes: 40, depth: 3)
        let items = makeVisualizationItems(
            [root, wrapper, firstFolder, secondFolder, firstFile, secondFile]
        )

        let families = TreemapColorFamilies.make(items: items)

        XCTAssertEqual(families[wrapper.id], 0)
        XCTAssertEqual(families[firstFolder.id], 0)
        XCTAssertEqual(families[firstFile.id], families[firstFolder.id])
        XCTAssertEqual(families[secondFolder.id], 1)
        XCTAssertEqual(families[secondFile.id], families[secondFolder.id])
    }

    func testTreemapColorsRetainProjectionFamiliesWhenRootAlreadyBranches() {
        let root = PresentedNode(id: NodeID(rawValue: 0), parent: nil, name: "Root", kind: .directory, bytes: 100, depth: 0)
        let first = PresentedNode(id: NodeID(rawValue: 1), parent: root.id, name: "First", kind: .directory, bytes: 60, depth: 1)
        let second = PresentedNode(id: NodeID(rawValue: 2), parent: root.id, name: "Second", kind: .directory, bytes: 40, depth: 1)
        let child = PresentedNode(id: NodeID(rawValue: 3), parent: second.id, name: "Child", kind: .regularFile, bytes: 40, depth: 2)
        let items = makeVisualizationItems([root, first, second, child])

        let families = TreemapColorFamilies.make(items: items)

        XCTAssertEqual(families[first.id], 0)
        XCTAssertEqual(families[second.id], 1)
        XCTAssertEqual(families[child.id], 1)
    }

    func testTreemapColorsFollowDominantWrapperPastTinyRootMetadata() {
        let root = PresentedNode(id: NodeID(rawValue: 0), parent: nil, name: "Root", kind: .directory, bytes: 100_000, depth: 0)
        let wrapper = PresentedNode(id: NodeID(rawValue: 1), parent: root.id, name: "data", kind: .directory, bytes: 99_900, depth: 1)
        let metadata = PresentedNode(id: NodeID(rawValue: 2), parent: root.id, name: ".metadata", kind: .regularFile, bytes: 100, depth: 1)
        let first = PresentedNode(id: NodeID(rawValue: 3), parent: wrapper.id, name: "zim", kind: .directory, bytes: 60_000, depth: 2)
        let second = PresentedNode(id: NodeID(rawValue: 4), parent: wrapper.id, name: "EVO-X2", kind: .directory, bytes: 39_900, depth: 2)
        let items = makeVisualizationItems([root, wrapper, metadata, first, second])

        let families = TreemapColorFamilies.make(items: items)

        XCTAssertEqual(families[wrapper.id], 0)
        XCTAssertEqual(families[first.id], 0)
        XCTAssertEqual(families[second.id], 1)
    }

    func testTreemapColorFamiliesRankMeaningfulSiblingsByWeight() {
        let root = PresentedNode(id: NodeID(rawValue: 0), parent: nil, name: "Root", kind: .directory, bytes: 100, depth: 0)
        let light = PresentedNode(id: NodeID(rawValue: 1), parent: root.id, name: "Light", kind: .regularFile, bytes: 10, depth: 1)
        let heavy = PresentedNode(id: NodeID(rawValue: 2), parent: root.id, name: "Heavy", kind: .regularFile, bytes: 60, depth: 1)
        let medium = PresentedNode(id: NodeID(rawValue: 3), parent: root.id, name: "Medium", kind: .regularFile, bytes: 30, depth: 1)

        let families = TreemapColorFamilies.make(
            items: makeVisualizationItems([root, light, heavy, medium])
        )

        XCTAssertEqual(families[heavy.id], 0)
        XCTAssertEqual(families[medium.id], 1)
        XCTAssertEqual(families[light.id], 2)
    }

    func testTreemapLargeNestedBranchGetsDistinctFamilies() {
        let root = PresentedNode(id: NodeID(rawValue: 0), parent: nil, name: "/", kind: .directory, bytes: 1000, depth: 0)
        let usr = PresentedNode(id: NodeID(rawValue: 1), parent: root.id, name: "usr", kind: .directory, bytes: 800, depth: 1)
        let opt = PresentedNode(id: NodeID(rawValue: 2), parent: root.id, name: "opt", kind: .regularFile, bytes: 200, depth: 1)
        let lib = PresentedNode(id: NodeID(rawValue: 3), parent: usr.id, name: "lib", kind: .directory, bytes: 800, depth: 2)
        let files = (0..<8).map { index in
            PresentedNode(id: NodeID(rawValue: UInt32(10 + index)), parent: lib.id,
                name: "package-\(index)", kind: .regularFile, bytes: 100, depth: 3)
        }
        let items = makeVisualizationItems([root, usr, opt, lib] + files)
        let families = TreemapColorFamilies.make(items: items)
        XCTAssertEqual(Set(files.compactMap { families[$0.id] }).count, 8)
        XCTAssertEqual(families, TreemapColorFamilies.make(items: items.reversed()))
        let hues = files.map { TreemapHierarchyPalette.components(family: families[$0.id]!, depth: 3) }
        for index in 1..<hues.count { XCTAssertNotEqual(hues[index], hues[index - 1]) }
    }

    func testTreemapHierarchyPaletteUsesTonalDepthWithinStableBranchHue() {
        let shallow = TreemapHierarchyPalette.components(family: 0, depth: 1)
        let deep = TreemapHierarchyPalette.components(family: 0, depth: 4)
        let neighboringBranch = TreemapHierarchyPalette.components(family: 1, depth: 1)

        XCTAssertNotEqual(shallow, deep)
        XCTAssertNotEqual(shallow, neighboringBranch)
        XCTAssertEqual(deep.red / shallow.red, deep.green / shallow.green, accuracy: 0.000_001)
        XCTAssertEqual(deep.green / shallow.green, deep.blue / shallow.blue, accuracy: 0.000_001)
        XCTAssertLessThan(deep.red, shallow.red)
        XCTAssertLessThan(deep.green, shallow.green)
        XCTAssertLessThan(deep.blue, shallow.blue)
    }

    func testTreemapLayoutIsDeterministicAndSafeForDegenerateAndSaturatedInput() {
        let root = PresentedNode(id: NodeID(rawValue: 0), parent: nil, name: "Root", kind: .directory, bytes: .max, depth: 0)
        let first = PresentedNode(id: NodeID(rawValue: 1), parent: root.id, name: "First", kind: .regularFile, bytes: .max, depth: 1)
        let second = PresentedNode(id: NodeID(rawValue: 2), parent: root.id, name: "Second", kind: .regularFile, bytes: .max, depth: 1)
        let zero = PresentedNode(id: NodeID(rawValue: 3), parent: root.id, name: "Zero", kind: .regularFile, bytes: 0, depth: 1)
        let items = makeVisualizationItems([root, first, second, zero])
        let viewport = ProductRect(x: 10, y: 20, width: 320, height: 180)

        let result = TreemapLayout.make(
            items: items, in: viewport, minimumBlockSize: 1,
            revision: Revision(rawValue: 8)
        )
        let repeated = TreemapLayout.make(
            items: items, in: viewport, minimumBlockSize: 1,
            revision: Revision(rawValue: 8)
        )

        XCTAssertEqual(result, repeated)
        XCTAssertEqual(result.blocks.count, 3)
        for block in result.blocks {
            XCTAssertTrue(block.rect.minX.isFinite)
            XCTAssertTrue(block.rect.minY.isFinite)
            XCTAssertTrue(block.rect.width.isFinite)
            XCTAssertTrue(block.rect.height.isFinite)
            XCTAssertGreaterThanOrEqual(block.rect.width, 0)
            XCTAssertGreaterThanOrEqual(block.rect.height, 0)
        }
        let zeroBlock = try! XCTUnwrap(result.blocks.first { $0.id == zero.id })
        XCTAssertEqual(zeroBlock.rect.size, ProductSize.zero)
        XCTAssertFalse(zeroBlock.isIndividuallyInteractive)

        let invalid = TreemapLayout.make(
            items: items,
            in: ProductRect(x: 0, y: 0, width: Double.nan, height: 100),
            minimumBlockSize: Double.infinity,
            revision: Revision(rawValue: 9)
        )
        XCTAssertEqual(invalid.viewport, .zero)
        XCTAssertTrue(invalid.blocks.isEmpty)
    }

    func testTreemapHitTestingOwnsSharedEdgesDeterministically() {
        let root = PresentedNode(id: NodeID(rawValue: 0), parent: nil, name: "Root", kind: .directory, bytes: 100, depth: 0)
        let first = PresentedNode(id: NodeID(rawValue: 1), parent: root.id, name: "First", kind: .regularFile, bytes: 50, depth: 1)
        let second = PresentedNode(id: NodeID(rawValue: 2), parent: root.id, name: "Second", kind: .regularFile, bytes: 50, depth: 1)
        let result = TreemapLayout.make(
            items: makeVisualizationItems([root, first, second]),
            in: ProductRect(x: 0, y: 0, width: 100, height: 100),
            minimumBlockSize: 1,
            revision: Revision(rawValue: 10)
        )
        let firstBlock = try! XCTUnwrap(result.blocks.first { $0.id == first.id })
        let secondBlock = try! XCTUnwrap(result.blocks.first { $0.id == second.id })

        XCTAssertEqual(firstBlock.rect.maxY, secondBlock.rect.minY, accuracy: 0.001)
        XCTAssertEqual(
            TreemapLayout.hitTest(ProductPoint(x: 50, y: firstBlock.rect.maxY), in: result)?.id,
            second.id
        )
        XCTAssertEqual(TreemapLayout.hitTest(ProductPoint(x: 100, y: 100), in: result)?.id, second.id)
        XCTAssertNil(TreemapLayout.hitTest(ProductPoint(x: -1, y: 50), in: result))
    }

    func testTreemapMinimumBlockSizeKeepsTinyAreaButUsesListFallback() {
        let root = PresentedNode(id: NodeID(rawValue: 0), parent: nil, name: "Root", kind: .directory, bytes: 1_000, depth: 0)
        let large = PresentedNode(id: NodeID(rawValue: 1), parent: root.id, name: "Large", kind: .regularFile, bytes: 999, depth: 1)
        let tiny = PresentedNode(id: NodeID(rawValue: 2), parent: root.id, name: "Tiny", kind: .regularFile, bytes: 1, depth: 1)
        let result = TreemapLayout.make(
            items: makeVisualizationItems([root, large, tiny]),
            in: ProductRect(x: 0, y: 0, width: 100, height: 100),
            minimumBlockSize: 2,
            revision: Revision(rawValue: 11)
        )
        let tinyBlock = try! XCTUnwrap(result.blocks.first { $0.id == tiny.id })

        XCTAssertGreaterThan(tinyBlock.rect.width * tinyBlock.rect.height, 0)
        XCTAssertFalse(tinyBlock.isIndividuallyInteractive)
        XCTAssertNil(TreemapLayout.hitTest(
            ProductPoint(x: tinyBlock.rect.midX, y: tinyBlock.rect.midY),
            in: result
        ))
    }

    func testDepthProjectionRetainsSunburstBoundaryOverflowFromDeeperTreemap() {
        let root = PresentedNode(id: NodeID(rawValue: 0), parent: nil, name: "Root", kind: .directory, bytes: 100, depth: 0)
        let one = PresentedNode(id: NodeID(rawValue: 1), parent: root.id, name: "One", kind: .directory, bytes: 100, depth: 1)
        let two = PresentedNode(id: NodeID(rawValue: 2), parent: one.id, name: "Two", kind: .directory, bytes: 100, depth: 2)
        let three = PresentedNode(id: NodeID(rawValue: 3), parent: two.id, name: "Three", kind: .directory, bytes: 100, depth: 3)
        let four = PresentedNode(id: NodeID(rawValue: 4), parent: three.id, name: "Four", kind: .directory, bytes: 100, depth: 4)
        let five = PresentedNode(id: NodeID(rawValue: 5), parent: four.id, name: "Five", kind: .directory, bytes: 100, depth: 5, hiddenDescendantDepth: 1)

        let result = VisualizationDepthProjection.make(
            items: makeVisualizationItems([root, one, two, three, four, five]),
            maximumDepth: 3
        )
        let boundary = try! XCTUnwrap(result.first { $0.id == three.id })
        let interior = try! XCTUnwrap(result.first { $0.id == two.id })

        XCTAssertEqual(result.map(\.id), [root.id, one.id, two.id, three.id])
        XCTAssertTrue(boundary.node.hasHiddenDescendants)
        XCTAssertEqual(boundary.node.hiddenDescendantDepth, 3)
        XCTAssertFalse(interior.node.hasHiddenDescendants)
    }

    func testTreemapFileTypeClassificationIsSemanticStableAndCaseInsensitive() {
        var rawID: UInt32 = 1
        func category(
            _ name: String,
            kind: NodeKind = .regularFile,
            aggregateMemberCount: Int = 0
        ) -> TreemapFileTypeCategory {
            defer { rawID += 1 }
            let node = PresentedNode(
                id: NodeID(rawValue: rawID), parent: NodeID(rawValue: 0), name: name,
                kind: kind, bytes: 1, depth: 1
            )
            return TreemapFileTypeClassifier.category(for: VisualizationItem(
                node: node,
                branch: 0,
                ancestry: [NodeID(rawValue: 0), node.id],
                aggregateMemberCount: aggregateMemberCount
            ))
        }

        XCTAssertEqual(category("Photos", kind: .directory), .folder)
        XCTAssertEqual(category("Diskit.APP", kind: .packageDirectory), .application)
        XCTAssertEqual(category("preview.HEIC"), .image)
        XCTAssertEqual(category("clip.mov"), .video)
        XCTAssertEqual(category("album.FLAC"), .audio)
        XCTAssertEqual(category("manual.pdf"), .document)
        XCTAssertEqual(category("backup.tar.gz"), .archive)
        XCTAssertEqual(category("Renderer.SWIFT"), .code)
        XCTAssertEqual(category("snapshot.sqlite3"), .data)
        XCTAssertEqual(category("flux_2_dev_q6p.ckpt"), .data)
        XCTAssertEqual(category("weights.safetensors"), .data)
        XCTAssertEqual(category("latest", kind: .symbolicLink), .link)
        XCTAssertEqual(category(".gitignore"), .other)
        XCTAssertEqual(category("socket", kind: .other), .other)
        XCTAssertEqual(category("Smaller Objects", kind: .other, aggregateMemberCount: 3), .smallerObjects)
    }

    func testTreemapUnknownColorVariantsAreStableByExtensionOrParent() {
        func item(_ name: String, id: UInt32, parent: UInt32) -> VisualizationItem {
            let node = PresentedNode(
                id: NodeID(rawValue: id),
                parent: NodeID(rawValue: parent),
                name: name,
                kind: .regularFile,
                bytes: 1,
                depth: 2
            )
            return VisualizationItem(
                node: node,
                branch: 0,
                ancestry: [NodeID(rawValue: 0), NodeID(rawValue: parent), node.id]
            )
        }

        let firstExtension = TreemapFileTypeClassifier.colorVariantSeed(
            for: item("one.opaque", id: 10, parent: 1)
        )
        let repeatedExtension = TreemapFileTypeClassifier.colorVariantSeed(
            for: item("two.OPAQUE", id: 11, parent: 2)
        )
        let differentExtension = TreemapFileTypeClassifier.colorVariantSeed(
            for: item("three.unknown", id: 12, parent: 1)
        )
        let firstBlob = TreemapFileTypeClassifier.colorVariantSeed(
            for: item("edabc92af63ad8b139", id: 13, parent: 3)
        )
        let siblingBlob = TreemapFileTypeClassifier.colorVariantSeed(
            for: item("4083f1f78e2730006a", id: 14, parent: 3)
        )
        let otherDirectoryBlob = TreemapFileTypeClassifier.colorVariantSeed(
            for: item("92b13467fda0", id: 15, parent: 4)
        )

        XCTAssertEqual(firstExtension, repeatedExtension)
        XCTAssertNotEqual(firstExtension, differentExtension)
        XCTAssertEqual(firstBlob, siblingBlob)
        XCTAssertNotEqual(firstBlob, otherDirectoryBlob)
    }

}
