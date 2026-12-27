import XCTest
@testable import DiskitScanner
import DiskitProductCore

@MainActor
final class WorkspaceSessionTests: XCTestCase {
    private func fixture() async throws -> (TreeStore, [String: NodeID]) {
        let store = TreeStore(scanID:ScanID(rawValue:71),root:.init(displayName:"root",kind:.directory,reportedBytes:0))
        var ids = ["root":store.rootID]
        for (symbol,name,parent,bytes) in [("left","left","root",0),("leftNote","note.txt","left",6144),("deep","deep","left",0),("deepReport","report.pdf","deep",2048),("right","right","root",0),("rightNote","note.txt","right",4096),("sample","sample.bin","root",4096)] {
            ids[symbol] = try await store.insert(.init(displayName:name,kind:bytes == 0 ? .directory : .regularFile,reportedBytes:UInt64(bytes)),under:ids[parent]!)
        }
        for id in ids.values { try await store.complete(id) }
        _ = await store.finishSuccess(unaccountedSpace:nil)
        return (store,ids)
    }
    func testLinkedSelectionRepeatKeepsRootZeroAndRetainedAncestorReveal() async throws {
        let (store,ids) = try await fixture()
        var session = ProductSession(); session.apply(.resetScan(store.scanID))
        let snapshot = await store.snapshot()
        var tree = TreeWorkspaceState()
        tree.synchronize(scan:store.scanID,root:store.rootID,revision:snapshot.revision,selection:nil)
        let context = try XCTUnwrap(tree.context)
        XCTAssertTrue(tree.setExpanded(ids["left"]!,true,context:context))
        XCTAssertTrue(tree.setExpanded(ids["deep"]!,true,context:context))
        for key in ["deepReport","rightNote","root"] {
            let id = ids[key]!
            XCTAssertEqual(session.apply(.click(id)),.selectionChanged)
            tree.select(session.navigation.selection)
            XCTAssertEqual(tree.selection,id)
            let request = try XCTUnwrap(tree.requestReveal(context:context))
            let path = try await store.treeAncestors(root:store.rootID,node:id)
            XCTAssertTrue(tree.complete(request,path:path))
            if key == "rightNote" {
                XCTAssertEqual(path.items.map(\.record.id),[ids["root"]!,ids["right"]!,ids["rightNote"]!])
                XCTAssertTrue(tree.expanded.contains(ids["right"]!))
                XCTAssertNotEqual(id,ids["leftNote"])
            }
            XCTAssertEqual(session.navigation.focus,store.rootID)
            XCTAssertEqual(session.navigation.history,[store.rootID])
            // A repeat click keeps the selection (D2 decision).
            XCTAssertEqual(session.apply(.click(id)),.selectionChanged); tree.select(session.navigation.selection)
            XCTAssertEqual(session.navigation.selection,id); XCTAssertEqual(tree.selection,id)
        }
    }
    func testBackParentHistoryAndStaleActivationUseOneSessionAuthority() async throws {
        let (store,ids) = try await fixture()
        var session = ProductSession(); session.apply(.resetScan(store.scanID))
        XCTAssertEqual(session.apply(.back),.none); XCTAssertEqual(session.apply(.parent),.none)
        for key in ["left","deep"] {
            let context = session.navigation.context
            XCTAssertEqual(session.apply(.activate(ids[key]!,parent:nil,kind:.directory,context:context)),.navigationChanged)
            XCTAssertEqual(session.apply(.activate(ids["right"]!,parent:nil,kind:.directory,context:context)),.none)
            let page = try await store.presentationPage(focusedNode:session.navigation.focus,visibleDepth:3,listPageSize:100)
            session.navigation.updateBreadcrumbs(page.hierarchy.breadcrumbs.map(\.record.id),context:session.navigation.context)
        }
        XCTAssertEqual(session.navigation.breadcrumbs,[ids["root"]!,ids["left"]!,ids["deep"]!])
        session.apply(.select(ids["deepReport"]!))
        XCTAssertEqual(session.apply(.back),.navigationChanged)
        XCTAssertNil(session.navigation.selection)
        XCTAssertEqual(session.navigation.focus,ids["left"])
        let left = try await store.presentationPage(focusedNode:session.navigation.focus,visibleDepth:3,listPageSize:100)
        XCTAssertEqual(left.listItems.map(\.record.id),[ids["leftNote"]!,ids["deep"]!,ids["deepReport"]!])
        XCTAssertEqual(left.listItems.map(\.record.aggregateBytes),[6144,2048,2048])
        XCTAssertTrue(session.navigation.canGoForward)
        session.apply(.navigate(ids["deep"]!))
        session.navigation.updateBreadcrumbs([ids["root"]!,ids["left"]!,ids["deep"]!],context:session.navigation.context)
        session.apply(.select(ids["deepReport"]!))
        XCTAssertEqual(session.apply(.parent),.navigationChanged)
        XCTAssertEqual(session.navigation.focus,ids["left"]); XCTAssertNil(session.navigation.selection)
        XCTAssertEqual(session.apply(.back),.navigationChanged)
        XCTAssertEqual(session.navigation.focus,ids["deep"])
        XCTAssertEqual(session.navigation.history,[ids["root"]!,ids["left"]!,ids["deep"]!,ids["left"]!])
    }
    func testIndependentEmphasisAndResultsRoundTripUseExistingSharedTypeState() async throws {
        let (store,ids) = try await fixture()
        var session = ProductSession(); session.apply(.resetScan(store.scanID)); session.apply(.select(ids["sample"]!))
        let page = try await store.presentationPage(focusedNode:store.rootID,visibleDepth:3,listPageSize:100)
        XCTAssertEqual(page.listItems.map(\.record.id),[ids["left"]!,ids["leftNote"]!,ids["rightNote"]!,ids["right"]!,ids["sample"]!,ids["deep"]!,ids["deepReport"]!])
        let projection = VisualizationProjector.make(from:page.hierarchy)
        let snapshot = await store.snapshot()
        let histogram = try FileTypeAggregator.aggregate(snapshot:snapshot,root:store.rootID,representedNodes:projection.items.compactMap { $0.record?.id })
        XCTAssertEqual(histogram.rows.map(\.type),["txt","bin","pdf"])
        XCTAssertEqual(histogram.rows.map(\.allocatedBytes),[10240,4096,2048])
        XCTAssertEqual(histogram.summary?.rows.map(\.count),[2,1,1])
        XCTAssertEqual(histogram.totalAllocatedBytes,16384)
        var types = FileTypeState(); types.setWorkspaceEnabled(true)
        types.synchronize(.init(scan:store.scanID,root:store.rootID,revision:snapshot.revision,representedNodes:projection.items.compactMap { $0.record?.id },requiresIndex:false),scanState:.completed)
        let request = try XCTUnwrap(types.takeRequest())
        XCTAssertTrue(types.complete(request,histogram:histogram,index:nil))
        let navigation = session.navigation.context
        XCTAssertTrue(types.emphasize(type:"txt",generation:types.generation))
        let classifications = Dictionary(uniqueKeysWithValues:TreemapTypeRegion.hierarchy(projection,histogram:histogram,type:types.emphasizedType).map { ($0.id,$0.match.rawValue) })
        for (symbol,value) in ["root":"partial","left":"partial","leftNote":"match","deep":"none","deepReport":"none","right":"match","rightNote":"match","sample":"none"] {
            XCTAssertEqual(classifications[ids[symbol]!],value)
        }
        XCTAssertFalse(types.enabled); XCTAssertNil(types.graph)
        XCTAssertEqual(session.navigation.selection,ids["sample"])
        XCTAssertEqual(session.navigation.context,navigation)
        XCTAssertTrue(types.emphasize(type:nil,generation:types.generation))
        XCTAssertTrue(TreemapTypeRegion.hierarchy(projection,histogram:histogram,type:nil).allSatisfy { $0.match == .inactive })
        for mode in [ResultsMode.fileType,.rankedItems,.fileType] {
            XCTAssertEqual(session.apply(.setResultsMode(mode)),.resultsModeChanged)
            types.setEnabled(mode == .fileType)
            XCTAssertEqual(types.histogram?.totalAllocatedBytes,16384)
            XCTAssertNil(types.takeRequest()) // ready cache survives same-scope mode return
            XCTAssertEqual(session.navigation.context,navigation)
        }
        let oldGeneration = types.generation
        session.apply(.resetScan(ScanID(rawValue:72))); types.reset(); types.setEnabled(session.resultsMode == .fileType)
        XCTAssertEqual(session.resultsMode,.fileType); XCTAssertTrue(types.enabled)
        XCTAssertNil(session.navigation.selection); XCTAssertNil(types.histogram); XCTAssertNil(types.emphasizedType)
        XCTAssertFalse(types.complete(request,histogram:histogram,index:nil))
        XCTAssertGreaterThan(types.generation,oldGeneration)
    }
}
