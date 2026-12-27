import DiskitLocalization
import XCTest
@testable import DiskitScanner
@testable import DiskitProductCore

@MainActor
final class FileTypeGraphTests: XCTestCase {
    func testGroupingConservesOwnedBytesAndPagesRealIdentities() async throws {
        let store = TreeStore(scanID: ScanID(rawValue: 1), root: DiscoveredEntry(displayName: "root", kind: .directory, reportedBytes: 77))
        let root = NodeID(rawValue: 0)
        let folder = try await store.insert(DiscoveredEntry(displayName: "nested", kind: .directory, reportedBytes: 123), under: root)
        var ids: [NodeID] = []
        for i in 0..<205 {
            ids.append(try await store.insert(DiscoveredEntry(displayName: "\(i).JPEG", kind: .regularFile, reportedBytes: 10), under: folder))
        }
        _ = try await store.insert(DiscoveredEntry(displayName: "notes.TXT", kind: .regularFile, reportedBytes: 5), under: root)
        _ = try await store.insert(DiscoveredEntry(displayName: "directory.jpg", kind: .directory, reportedBytes: 999), under: root)
        let unfinished = try FileTypeIndex.build(snapshot: await store.snapshot(), root: root)
        XCTAssertTrue(unfinished.incomplete)
        XCTAssertTrue(unfinished.members(type: "jpg", offset: 0, limit: 1)[0].incomplete)
        for record in await store.snapshot().records { try await store.complete(record.id) }
        _ = await store.finishSuccess(unaccountedSpace: nil)
        let index = try FileTypeIndex.build(snapshot: await store.snapshot(), root: root)
        XCTAssertFalse(index.incomplete)
        XCTAssertFalse(index.members(type: "jpg", offset: 0, limit: 1)[0].incomplete)
        XCTAssertEqual(index.totalBytes, 2055)
        XCTAssertEqual(index.groups.map(\.type), ["jpg", "txt"])
        let overview = FileTypeGraphPage.make(index: index)
        XCTAssertEqual(overview.nodes.first?.nameMessage?.key, .graph_all_types)
        XCTAssertTrue(overview.nodes.filter { !$0.synthetic }.allSatisfy { $0.nameMessage == nil })
        XCTAssertEqual(overview.nodes.filter { $0.depth == 1 }.reduce(0) { $0 + $1.bytes }, 2055)
        XCTAssertTrue(overview.nodes.filter(\.synthetic).allSatisfy { $0.id >= index.syntheticBase })
        for item in overview.visualization {
            let details = ChartItemDetails.synthetic(item: item, graph: overview)
            let node = try XCTUnwrap(overview.nodes.first { $0.id == item.id.rawValue })
            XCTAssertEqual(details != nil, node.synthetic)
            if node.synthetic {
                XCTAssertEqual(details?.bytes, node.bytes)
                XCTAssertEqual(details?.disclosureKey, "workspace.detail-type")
            }
        }
        let first = FileTypeGraphPage.make(index: index, selectedType: "jpg")
        let last = FileTypeGraphPage.make(index: index, selectedType: "jpg", page: 1)
        XCTAssertEqual(last.nodes.first { $0.nameMessage?.key == .graph_other_files }?.nameMessage?.count, 200)
        XCTAssertEqual(first.pages, 2); XCTAssertEqual(first.members.count, 200); XCTAssertEqual(last.members.count, 5)
        XCTAssertEqual(first.members.map(\.id) + last.members.map(\.id), ids)
        XCTAssertEqual(first.members.first?.relativeParentPath, "nested")
        XCTAssertEqual(first.selectedMembers(folder, index: index), Set(first.members.map(\.id)))
        XCTAssertEqual(last.selectedMembers(root, index: index), Set(last.members.map(\.id)))
        XCTAssertTrue(last.selectedMembers(ids[0], index: index).isEmpty)
        XCTAssertTrue(first.selectedMembers(NodeID(rawValue: index.syntheticBase), index: index).isEmpty)
        let chart = first.visualization
        XCTAssertEqual(chart.map(\.id.rawValue), first.nodes.map(\.id))
        XCTAssertEqual(chart.first?.weight, 2050)
        XCTAssertEqual(chart.first(where: { $0.id == ids[0] })?.ancestry,
            [NodeID(rawValue: index.syntheticBase), ids[0]])
        // Graph ancestry is synthetic; filesystem selection uses the retained index.
        XCTAssertFalse(chart.first(where: { $0.id == ids[0] })!.ancestry.contains(folder))
        XCTAssertEqual(first.nodes.filter { $0.depth == 1 }.reduce(0) { $0 + $1.bytes }, 2050)
        XCTAssertEqual(last.nodes.filter { $0.depth == 1 }.reduce(0) { $0 + $1.bytes }, 2050)
        XCTAssertTrue(Set(first.members.map(\.id)).isDisjoint(with: last.members.map(\.id)))
        XCTAssertEqual(FileTypeGraphPage.make(index: index, selectedType: "missing").selectedType, "")
        XCTAssertEqual(FileTypeGraphPage.make(index: index, selectedType: "jpg", page: 999).page, 1)
    }
    func testIndexUsesContributedBytesForHardLinksAndScope() async throws {
        let store = TreeStore(scanID: ScanID(rawValue: 1), root: DiscoveredEntry(displayName: "root", kind: .directory, reportedBytes: 0))
        let root = NodeID(rawValue: 0)
        let folder = try await store.insert(DiscoveredEntry(displayName: "folder", kind: .directory, reportedBytes: 0), under: root)
        let identity = StorageIdentity.hardLink(StorageObjectKey(scope: VolumeScopeID(low: 1), object: 7))
        for name in ["first.bin", "second.bin"] {
            _ = try await store.insert(DiscoveredEntry(displayName: name, kind: .regularFile, reportedBytes: 100, storageIdentity: identity), under: folder)
        }
        _ = try await store.insert(DiscoveredEntry(displayName: "outside.txt", kind: .regularFile, reportedBytes: 50), under: root)
        _ = await store.finishSuccess(unaccountedSpace: nil)
        let index = try FileTypeIndex.build(snapshot: await store.snapshot(), root: folder)
        XCTAssertEqual(index.groups.count, 1)
        XCTAssertEqual(index.groups.first?.count, 2)
        XCTAssertEqual(index.totalBytes, 100)
        XCTAssertEqual(index.members(type: "bin", offset: 0, limit: 200).map(\.bytes).sorted(), [0,100])
    }
    func testOverviewIsBoundedAndRetainsAllTypeBytes() async throws {
        let store = TreeStore(scanID: ScanID(rawValue: 1), root: DiscoveredEntry(displayName: "root", kind: .directory, reportedBytes: 0))
        for i in 0..<150 {
            _ = try await store.insert(DiscoveredEntry(displayName: "file.type\(i)", kind: .regularFile, reportedBytes: 10), under: NodeID(rawValue: 0))
        }
        _ = await store.finishSuccess(unaccountedSpace: nil)
        let index = try FileTypeIndex.build(snapshot: await store.snapshot(), root: NodeID(rawValue: 0))
        let graph = FileTypeGraphPage.make(index: index)
        XCTAssertEqual(graph.nodes.filter { $0.depth == 1 }.count, 129)
        XCTAssertEqual(graph.nodes.filter { $0.depth == 1 }.reduce(0) { $0 + $1.bytes }, 1500)
        XCTAssertEqual(FileTypeGraphPage.make(index: index, selectedType: "type149").members.count, 1)
    }
}
