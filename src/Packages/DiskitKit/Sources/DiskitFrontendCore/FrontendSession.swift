import DiskitLocalization
import DiskitProductCore
import Dispatch
import Foundation
import DiskitScanner

public typealias SnapshotCallback = @convention(c) (
    UnsafeMutableRawPointer?,
    UnsafePointer<UInt8>?,
    Int
) -> Void

private extension ProductScanPhase {
    init(bridgeState: String) {
        switch bridgeState {
        case "scanning": self = .scanning
        case "cancelling": self = .cancelling
        case "complete": self = .completed
        case "stale": self = .stale
        case "cancelled": self = .cancelled
        case "failed": self = .failed
        default: self = .idle
        }
    }
}

private struct BridgeProgress: Codable, Sendable {
    let nodes: UInt64
    let completedContainers: UInt64
    let pendingContainers: UInt64
    let bytes: UInt64
    let issues: UInt64
    let issueCounts: [BridgeIssueCount]
    let recoverableIOCodes: [Int32]
    let phase: String
    let totalNodes: UInt64
    let totalBytes: UInt64
}

private struct BridgeIssueCount: Codable, Sendable {
    let category: String
    let count: UInt64
}

private struct BridgeBreadcrumb: Codable, Sendable {
    let id: UInt32
    let name: String
}

private struct BridgeVisualizationItem: Codable, Sendable, Equatable {
    let id: UInt32
    let parent: UInt32?
    let name: String
    let kind: String
    let depth: Int
    let branch: Int
    let ancestry: [UInt32]
    let bytes: UInt64
    let incomplete: Bool
    let hiddenDepth: Int
    let aggregate: Bool
    let aggregateMembers: Int
    var nameMessage: ProductMessage? = nil
    /// A type-grouped file's folder relative to the focused folder, since its
    /// chart parent is a type group; absent for every other entry.
    var relativeParentPath: String? = nil
}

private struct BridgeListItem: Codable, Sendable, Equatable {
    let id: UInt32
    let parent: UInt32?
    let name: String
    let relativeParentPath: String
    let kind: String
    let bytes: UInt64
    let incomplete: Bool
    let aggregate: Bool
    let aggregateMembers: Int
    var nameMessage: ProductMessage? = nil
}

private struct BridgeFileTypeRow: Codable, Sendable {
    let type: String
    let percentage: Double
    let bytes: UInt64
}

private struct BridgeCapabilities: Codable, Sendable {
    let canCancel: Bool
    let canRescan: Bool
    let canGoBack: Bool
    let canGoForward: Bool
    let canGoToParent: Bool
}

private struct BridgeGatheredItem: Codable, Sendable {
    let id: UInt32
    let name: String
    let relativeParentPath: String
    let bytes: UInt64
    let directory: Bool
    let status: String
    let message: String
    var localizedMessage: ProductMessage? = nil
}
private struct BridgeInspectionResult: Codable, Sendable {
    let request: UInt64
    let node: UInt32
    let path: String?
    let errorMessage: ProductMessage?
}
// C function pointers have no Swift captures. Native context lifetime is protected
// by FrontendSession.callbackLock and the same teardown contract as snapshots.
private struct InspectionCompletion: @unchecked Sendable {
    let callback: SnapshotCallback
    let context: UnsafeMutableRawPointer?
}
private struct BridgeGatheredState: Codable, Sendable {
    var items: [BridgeGatheredItem] = []
    /// The shown items the collection covers, and those a run has changed:
    /// each list in ascending node order, every synthetic item (whose display
    /// ID follows every node's) after every node. Clients rely on the order:
    /// they search and compare the lists as published, unsorted.
    var covered: [UInt32] = []
    var operated: [UInt32] = []
    var mode = false
    var running = false
    var canRun = false
    var completed = 0
    var total = 0
    var prompt: GatheredPrompt?
    var error = ""
    var errorMessage: ProductMessage? = nil
}
private struct PreparedGatheredItem: Sendable {
    let item: GatheredItem
    let target: InspectionTarget
    let native: FrontendGatheredTarget
}

private struct BridgeFileTypeGraph: Codable, Sendable {
    let selectedType: String
    let page: Int
    let pages: Int
    let totalMembers: Int
}

private struct BridgeAggregatePage: Codable, Sendable {
    let id: UInt32
    let page: Int
    let pages: Int
    let totalMembers: Int
    let state: String
}

private struct BridgeSnapshot: Encodable, Sendable {
    var treeWorkspace: BridgeTreeWorkspace? = nil
    var treemapTypes: BridgeTreemapTypes? = nil
    var successfulEmpty: Bool = false
    var failedWithoutResults: Bool = false
    var statusMessage: ProductMessage? = nil
    var guidanceMessage: ProductMessage? = nil
    /// What changed after the result was presented; set only while stale.
    var staleCauseMessage: ProductMessage? = nil
    /// The stale status line including the cause; set only while stale.
    var staleStatusMessage: ProductMessage? = nil
    var capacity: CapacityPresentation? = nil
    var aggregatePage: BridgeAggregatePage? = nil
    var gathered: BridgeGatheredState? = nil
    var errorMessage: ProductMessage? = nil
    var fileTypeErrorMessage: ProductMessage? = nil
    let schema: Int
    let state: String
    let stateText: String
    let error: String?
    let rootName: String
    let metric: String
    let metricLabel: String
    let revision: UInt64
    let focusedNode: UInt32
    let selectedNode: UInt32?
    let validatedInspectionNode: UInt32?
    var validatedInspectionPath: String? = nil
    var fileTypeGraph: BridgeFileTypeGraph? = nil
    let ascending: Bool
    let stale: Bool
    let elapsedMilliseconds: UInt64
    let progress: BridgeProgress
    let breadcrumbs: [BridgeBreadcrumb]
    var visualization: [BridgeVisualizationItem]
    var list: [BridgeListItem]
    let totalListCount: Int
    let listMode: String
    let fileTypeState: String
    let fileTypeError: String?
    let fileTypeTotalBytes: UInt64
    let fileTypes: [BridgeFileTypeRow]
    let capabilities: BridgeCapabilities
    let performance: FrontendPerformance?
}

package final class FrontendSession: @unchecked Sendable {
    private let service: ScanService
    private let environment: FrontendEnvironment
    private let callbackLock = NSLock()
    private let stateLock = NSLock()
    // Encoded bytes of the largest snapshot arrays, reused while unchanged.
    private let encodingLock = NSLock()
    private var visualizationFragment = EncodedFragment<[BridgeVisualizationItem]>()
    private var listFragment = EncodedFragment<[BridgeListItem]>()
    private var typeRegionsFragment = EncodedFragment<[BridgeTreemapTypes.Region]>()
    // Also under encodingLock: one encoder, whose configuration never changes,
    // and the last snapshot's bytes, overwritten by the next. Callbacks get only
    // a pointer for the call; a snapshot still in a callback when the next is
    // encoded keeps its bytes, since the buffer is then copied on write.
    private let encoder = JSONEncoder()
    private var encodedSnapshot = Data()
    // One encoder for the tree, item and inspection replies, used only under
    // callbackLock, which already serialises their delivery. Never configured.
    private let replyEncoder = JSONEncoder()
    private let replyEncodingFault: (any Error)?
    private let snapshotEncodingFault: (@Sendable () -> (any Error)?)?
    private static let visualizationMember = JSONFragments.member("visualization")
    private static let listMember = JSONFragments.member("list")
    private static let regionsMember = JSONFragments.member("regions")
    private var aggregateExpansion = AggregateExpansion()
    private var initialVolumeStatistics: VolumeStatistics?
    private var callback: SnapshotCallback?
    private var callbackContext: UnsafeMutableRawPointer?
    private var eventTask: Task<Void, Never>?
    private var commandTask: Task<Void, Never>?
    private var startGeneration: UInt64 = 0
    // The presented scan and the path its relative components resolve under.
    // They change together: a start that installs its ScanHandle sets them,
    // and detachPresentedScanLocked or a superseded install clears them.
    private var scanID: ScanID?
    private var scanRoot = ""
    // The scan the service holds (active or retained); a start must replace it.
    private var replaceableScan: ScanID?
    private var treeWorkspace = TreeWorkspaceState()
    private var treeWorkspaceEnabled = false
    private var productSession = ProductSession()
    private var navigation: NavigationState {
        get { productSession.navigation }
        set {
            let tree = (productSession.navigation.scan, productSession.navigation.focus, productSession.navigation.selection)
            productSession.navigation = newValue
            // The tree follows only the scan, focus and selection: each
            // publication's breadcrumbs and initial /home check leave it as
            // it was.
            if (newValue.scan, newValue.focus, newValue.selection) != tree { synchronizeTreeNavigation() }
        }
    }

    // Called under stateLock. The platform policy for type-grouped graphs.
    private var groupsFileTypes: Bool { environment.supportsFileTypeGrouping }

    // Called under stateLock. Navigation remains the single selection/root
    // authority for tree, graph and actions, including legacy navigation commands.
    private func synchronizeTreeNavigation() {
        guard let scan = navigation.scan else { treeWorkspace.reset(); return }
        let revision = treeWorkspace.context?.scan == scan ? treeWorkspace.context!.revision : Revision(rawValue: 0)
        treeWorkspace.synchronize(scan: scan, root: navigation.focus, revision: revision,
                                  selection: navigation.selection)
    }
    private var focusedNode: NodeID { navigation.focus }
    private var selectedNode: NodeID? {
        get { navigation.selection }
        set {
            productSession.apply(.select(newValue))
            synchronizeTreeNavigation()
        }
    }
    private var validatedInspectionNode: NodeID?
    private var validatedInspectionPath: String?
    private var fileTypes = FileTypeState()
    /// The type graph a publication made last, with what it read. A
    /// publication or an activation makes the graph again only when what it
    /// reads changes, and once for all its readers.
    private var fileTypeGraph: (key: FileTypeGraphKey, graph: FileTypeGraphPage)?
    /// What the last publication made from its presentation page, and from
    /// that page and the file-type state. The next publication reuses it
    /// while the scanner hands that page back (the scan, its revision and the
    /// query's arguments unchanged) and the file-type state keeps its version,
    /// which advances with every change of the state.
    private var heldPresentation: HeldPresentation?
    private struct HeldPresentation {
        let page: ScanPresentationPage
        let catalog: AggregateCatalog
        let projection: VisualizationProjectionPage
        let fileTypeScope: FileTypeScope
        let visualization: [BridgeVisualizationItem]
        let list: [BridgeListItem]
        var types: HeldTypes?
    }
    // simplified: the type values are held with their page, so a new page
    // (another focus, revision or list order) makes them again, even the type
    // rows and grouped chart, which read only the file-type state.
    // A focus or revision change changes that state too; hold those apart by
    // the version alone if a sort change's cost matters.
    private struct HeldTypes {
        let version: UInt64
        let treemapTypes: BridgeTreemapTypes?
        let rows: [BridgeFileTypeRow]
        typealias Grouped = (visualization: [BridgeVisualizationItem], members: [BridgeListItem]?, state: BridgeFileTypeGraph)
        /// The type-grouped chart, its members and its page, when grouping shows.
        let grouped: Grouped?
    }
    /// Off, every publication projects anew; tests compare the two.
    package var reusesProjections: Bool {
        get { stateLock.withLock { reusesProjectionsValue } }
        set { stateLock.withLock { reusesProjectionsValue = newValue } }
    }
    private var reusesProjectionsValue = true
    /// Off, every snapshot carries the Treemap types' regions, with their
    /// file counts, in every state, as before 2026-12-08; tests compare the
    /// two. Set before the first publication.
    package var omitsUnreadTypeData: Bool {
        get { stateLock.withLock { omitsUnreadTypeDataValue } }
        set { stateLock.withLock { omitsUnreadTypeDataValue = newValue } }
    }
    private var omitsUnreadTypeDataValue = true
    /// Publications that made the presentation's parts, and the type values,
    /// anew rather than reusing them; tests read it.
    package var projections: (presentations: Int, typeValues: Int) { stateLock.withLock { projectionCounts } }
    private var projectionCounts = (presentations: 0, typeValues: 0)
    private var fileTypeTask: Task<Void, Never>?
    private var sortAscending: Bool { productSession.rankedSort.ascending }
    private var listMode: String { productSession.resultsMode == .fileType ? "fileType" : "ranked" }
    private var fileTypeState: String { fileTypes.phase.rawValue }
    private var fileTypeError: String? { fileTypes.error?.english }
    private var fileTypeMessage: ProductMessage? { fileTypes.error }
    private var fileTypeHistogram: FileTypeHistogram? { fileTypes.histogram }
    // The requested root, which a failed start also describes. Never join
    // scan-relative paths to it; use scanRoot.
    private var rootPath = ""
    private var rootName = ""
    private var metric = ScanMetric.allocatedBytes
    private var progress = ScanProgress(
        discoveredNodes: 0,
        completedContainers: 0,
        pendingContainers: 0,
        knownBytes: 0,
        issueCount: 0
    )
    private var state = "idle"
    private var stateText = ProductMessage(.bridge_ready).english
    /// The last error's diagnostic description and its keyed message.
    private var lastError: (text: String, message: ProductMessage)?
    private var stale = false
    private var staleCause: SnapshotStaleCause?
    private var cancelRequested = false
    private var elapsedTime = ScanElapsedTime()
    private var mftPreparing = false
    // A start has been asked for and has not yet installed its scan or ended;
    // it may be waiting for the running scan to end.
    private var startPending = false
    /// The rescan of the open folder under way, with what the
    /// session showed before it, for a cancelled or failed one to show again.
    private struct FolderRescan {
        let folder: NodeID
        let token: UInt64
        let state: String
        let stateText: String
        let progress: ScanProgress
        let elapsedTime: ScanElapsedTime
        let issueDetails: ScanIssueDetails
        let lastError: (text: String, message: ProductMessage)?
        /// Why the results are stale, also when they become so meanwhile.
        var stale: (cause: SnapshotStaleCause?, revision: Revision)?
    }
    private var folderRescan: FolderRescan?
    private var folderRescanToken: UInt64 = 0
    /// The results' revision after the last folder rescan: an invalidation
    /// of an earlier one no longer concerns them.
    private var rescannedRevision = Revision(rawValue: 0)
    private var issueDetails = ScanIssueDetails()
    private var progressPhase = "scan"
    private var progressTotalNodes: UInt64 = 0
    private var progressTotalBytes: UInt64 = 0
    private var lastMFTProgressEmission: UInt64 = 0
    private var nativePerformance: (@Sendable (Duration, ScanStageTimings, Duration) -> FrontendPerformance)?
    private var performance: FrontendPerformance?

    /// `replyEncodingFault`, for tests only, is thrown in place of each reply's
    /// encoding (not its failed form's), so a test can see the failure
    /// reported. `snapshotEncodingFault`, for tests only, is asked
    /// before each snapshot's encoding, the error form's included, and a
    /// fault it returns is thrown in place of that encoding.
    package init(environment: FrontendEnvironment, callback: @escaping SnapshotCallback, context: UnsafeMutableRawPointer?,
                 continuing productSession: ProductSession = ProductSession(), service: ScanService = ScanService(),
                 replyEncodingFault: (any Error)? = nil, snapshotEncodingFault: (@Sendable () -> (any Error)?)? = nil) {
        self.environment = environment
        self.service = service
        self.replyEncodingFault = replyEncodingFault
        self.snapshotEncodingFault = snapshotEncodingFault
        self.callback = callback
        callbackContext = context
        self.productSession = productSession
        self.productSession.apply(.resetScan(nil))
        fileTypes.setEnabled(self.productSession.resultsMode == .fileType)
        emitEmptySnapshot()
    }

    /// A new transport/scanner lifetime within the same application session.
    /// The shared reset decides what survives; no scan/query state is reused.
    /// Like shutdown, this must not be called from inside a snapshot callback.
    package func replacement(callback: @escaping SnapshotCallback, context: UnsafeMutableRawPointer?,
                             service: ScanService = ScanService()) -> FrontendSession {
        shutdown()
        let continuing = stateLock.withLock { productSession }
        return FrontendSession(environment: environment, callback: callback, context: context, continuing: continuing,
                               service: service)
    }

    private var publicationSequence: UInt64 = 0
    // Preserve the existing bridge cadence on Linux and Windows. Native macOS
    // adoption will select the documented macOS profile on that host.
    private var refreshScheduler = RefreshScheduler(policy: .linux)
    private var refreshTask: Task<Void, Never>?
    private var refreshStopped = false

    /// What the type graph reads: grouping on, the index, named by its scan,
    /// root and revision (the scanner advances the revision with every change
    /// of the tree), and the selected type and page. nil when there
    /// is no graph.
    private struct FileTypeGraphKey: Equatable {
        let scan: ScanID, root: NodeID, revision: Revision, type: String, page: Int
        init?(_ state: FileTypeState) {
            guard state.enabled, let index = state.index else { return nil }
            scan = index.scan; root = index.root; revision = index.revision
            type = state.selectedType; page = state.page
        }
    }
    /// `state`'s graph: `held`'s graph when it was made from what `state`'s
    /// graph reads, else a new one.
    private static func graph(for state: FileTypeState,
        held: (key: FileTypeGraphKey, graph: FileTypeGraphPage)?) -> FileTypeGraphPage? {
        guard let key = FileTypeGraphKey(state) else { return nil }
        return held?.key == key ? held?.graph : state.graph
    }

    private func resetRefresh(stopped: Bool = false) {
        refreshScheduler.reset()
        refreshTask?.cancel(); refreshTask = nil
        refreshStopped = stopped
        publicationSequence &+= 1
    }
    private var gatheredSession = GatheredSessionState()
    private let gatheredDecisions = GatheredDecisionCoordinator()
    private var gatherTask: Task<Void, Never>?
    private var gatherOperationTask: Task<Void, Never>?
    private var gatherScanState: CoreScanState? {
        switch state { case "complete": .completed; case "stale": .stale; default: nil }
    }
    private var gatheredTargets: [NodeID: PreparedGatheredItem] = [:]

    package func gatherMode(_ enabled: Bool) {
        // The mode already set changes nothing and publishes nothing.
        let changed = stateLock.withLock {
            guard gatheredSession.mode != enabled else { return false }
            gatheredSession.mode = enabled
            return true
        }
        if changed { refresh() }
    }

    package func clearGathered(publishChange: Bool = true, resetMode: Bool = false) {
        // A refused clear (a run going), or one with nothing shown to clear,
        // publishes nothing; it still turns away the preparations under way.
        // Outcomes belong to collection items, and `completed`
        // never passes `total`.
        let changed = stateLock.withLock {
            let shown = !gatheredSession.collection.items.isEmpty || gatheredSession.total != 0
                || gatheredSession.errorMessage != nil
                || resetMode && (gatheredSession.mode || !gatheredSession.mutated.items.isEmpty)
            guard gatheredSession.clear(resetMode: resetMode) else { return false }
            gatheredTargets.removeAll()
            return shown
        }
        if publishChange && changed { refresh() }
    }

    package func removeGathered(_ rawID: UInt32) {
        let id = NodeID(rawValue: rawID)
        // A refused removal (a run going), or one of an item not gathered,
        // publishes nothing; an item's outcome goes with it.
        let changed = stateLock.withLock {
            let held = gatheredSession.collection.contains(id)
            guard gatheredSession.remove(id) else { return false }
            gatheredTargets.removeValue(forKey: id)
            return held
        }
        if changed { refresh() }
    }

    package func toggleGathered(_ rawID: UInt32, selectingTarget: Bool = true) {
        guard let prepareGathered = environment.prepareGathered else { return }
        let id = NodeID(rawValue: rawID)
        stateLock.withLock {
            guard let scan = scanID, !gatheredSession.running, id.rawValue != 0 else { return }
            // Selection belongs to the input command. Async preparation must not
            // overwrite a newer selection or navigation when it completes.
            let selected = selectingTarget && selectedNode != id
            if selectingTarget { selectedNode = id }
            let prior = gatherTask
            let epoch = gatheredSession.epoch
            let root = scanRoot
            gatherTask = Task { [weak self] in
                await prior?.value
                guard let self, !Task.isCancelled else { return }
                // One publication for what the command and its preparation
                // changed: the selection, the collection or the error. A
                // refused toggle with nothing else changed publishes nothing,
                // and an ineligible item's selection is published.
                var changed = selected
                do {
                    // The rows from the root to the item, in one walk: the
                    // item's record, name and ancestry, and the folders
                    // between, by their display names, as list rows show
                    // them. Raw components are platform encodings (UTF-16 on
                    // Windows).
                    let path = try await service.treeAncestors(scan: scan, root: NodeID(rawValue: 0), node: id)
                    guard let row = path.items.last, ItemActionEligibility(node: id, kind: row.record.kind,
                        synthetic: false, gathering: false).gather else {
                        if changed { await publish() }
                        return
                    }
                    let target = try await service.inspectionTarget(scan: scan, node: id)
                    let native = try prepareGathered(target, root)
                    let item = GatheredItem(id: id, name: row.displayName,
                        relativeParentPath: path.items.dropFirst().dropLast().lazy.map(\.displayName)
                            .joined(separator: "/"),
                        bytes: row.record.aggregateBytes, kind: row.record.kind,
                        ancestry: path.items.map(\.record.id))
                    let toggled = stateLock.withLock {
                        guard scanID == scan, gatheredSession.epoch == epoch, !gatheredSession.running else { return false }
                        // Only the IDs that leave lose their targets.
                        guard gatheredSession.toggle(item, epoch: epoch, dropped: { gatheredTargets[$0] = nil }) else { return false }
                        if gatheredSession.collection.contains(id) {
                            gatheredTargets[id] = PreparedGatheredItem(item: item, target: target, native: native)
                        }
                        return true
                    }
                    changed = changed || toggled
                } catch {
                    let failed = stateLock.withLock {
                        guard scanID == scan else { return false }
                        let shown = gatheredSession.errorMessage
                        gatheredSession.preparationFailed((error as? GatheredActionError)?.localizedMessage
                            ?? ProductMessage(.operation_failed, messages: ["detail": ProductMessage(error: error)]), epoch: epoch)
                        return gatheredSession.errorMessage != shown
                    }
                    changed = changed || failed
                }
                if changed { await publish() }
            }
        }
    }

    // Caller holds stateLock so collection inputs and presentation are captured together.
    private func gatheredSnapshotLocked() -> BridgeGatheredState {
        var value = BridgeGatheredState()
        value.mode = gatheredSession.mode
        value.running = gatheredSession.running
        value.completed = gatheredSession.completed
        value.total = gatheredSession.total
        value.error = gatheredSession.errorMessage?.english ?? ""
        value.errorMessage = gatheredSession.errorMessage
        value.prompt = gatheredDecisions.prompt
        value.items = gatheredSession.collection.items.map { item in
            let outcome = gatheredSession.outcomes[item.id]
            return BridgeGatheredItem(id: item.id.rawValue, name: item.name,
                relativeParentPath: item.relativeParentPath, bytes: item.bytes,
                directory: item.isDirectory, status: outcome?.status ?? "",
                message: outcome?.message ?? "", localizedMessage: outcome?.localizedMessage)
        }
        value.canRun = gatheredSession.canRun(scanState: gatherScanState)
        return value
    }

    /// `values` are the collection, the operated collection and
    /// `gatheredSnapshotLocked()`, read together in the publication's state
    /// acquisition. A failed coverage query throws, so the publication
    /// reports it as it reports a failed presentation query.
    private func projectGatheredSnapshot(scan: ScanID,
                                         values: (GatheredCollection, GatheredCollection, BridgeGatheredState),
                                         visualization: [BridgeVisualizationItem],
                                         list: [BridgeListItem]) async throws -> BridgeGatheredState {
        // Coverage queries suspend. Never pair their results with a newer collection
        // at emit time: a removed directory would remain covered and reject re-add.
        // Empty collections cover nothing, so the coverage stays empty without
        // the query or its inputs.
        guard !values.0.items.isEmpty || !values.1.items.isEmpty else { return values.2 }
        var syntheticParents: [UInt32: UInt32] = [:]
        for item in visualization where item.aggregate { syntheticParents[item.id] = item.parent }
        for item in list where item.aggregate { syntheticParents[item.id] = item.parent }
        // The shown nodes and the synthetic parents, in one set, without
        // duplicates or interim arrays.
        var unique = Set<NodeID>(minimumCapacity: visualization.count(where: { !$0.aggregate })
            + list.count(where: { !$0.aggregate }) + syntheticParents.count)
        for item in visualization where !item.aggregate { unique.insert(NodeID(rawValue: item.id)) }
        for item in list where !item.aggregate { unique.insert(NodeID(rawValue: item.id)) }
        for parent in syntheticParents.values { unique.insert(NodeID(rawValue: parent)) }
        // One query and one walk answer both, with no array made from the
        // set; an empty collection is not walked for.
        var (covered, changed) = try await service.gatheredCoverage(
            scan: scan, nodes: unique, gathered: values.0, operated: values.1)
        if !syntheticParents.isEmpty {
            let coveredParents = Set(covered)
            let changedParents = Set(changed)
            for (id, parent) in syntheticParents {
                if coveredParents.contains(NodeID(rawValue: parent)) { covered.append(NodeID(rawValue: id)) }
                if changedParents.contains(NodeID(rawValue: parent)) { changed.append(NodeID(rawValue: id)) }
            }
        }
        var snapshot = values.2
        snapshot.covered = covered.map(\.rawValue)
        snapshot.operated = changed.map(\.rawValue)
        // Published in node order, each synthetic item after every node: the
        // query and the synthetic items come in a set's and a dictionary's
        // iteration order, which differs between two publications of one
        // state, so a client comparing them would see a change.
        snapshot.covered.sort()
        snapshot.operated.sort()
        return snapshot
    }

    package func gatheredOperationRunning() -> Bool {
        stateLock.withLock { gatheredSession.running }
    }

    package func cancelGatheredOperation() {
        let (task, run, running) = stateLock.withLock {
            (gatherOperationTask, gatheredSession.epoch, gatheredSession.running)
        }
        // Cancellation handlers can run synchronously and acquire stateLock.
        task?.cancel()
        gatheredDecisions.cancel(run: run)
        // With no run going there is nothing to cancel, and nothing to
        // publish; a run's end publishes its own state.
        if running { refresh() }
    }

    package func decideGathered(_ prompt: UInt64, choice: String, applyAll: Bool) {
        guard let decision = GatheredDecision(rawValue: choice) else { return }
        if gatheredDecisions.resolve(id: prompt, decision: decision, applyAll: applyAll) { refresh() }
    }

    package func runGathered(action rawAction: String, destination: String?,
                             destinationIsRepresentable: Bool = true) {
        guard environment.prepareGathered != nil else { return }
        guard let action = GatheredAction(rawValue: rawAction) else { return }
        // A refused run changes nothing and publishes nothing.
        let began = stateLock.withLock {
            guard let scan = scanID else { return false }
            let targets = gatheredSession.collection.items.compactMap { gatheredTargets[$0.id] }
            guard targets.count == gatheredSession.collection.items.count,
                  let run = gatheredSession.begin(scanState: gatherScanState) else { return false }
            gatheredDecisions.begin(run: run)
            gatherOperationTask = Task { [weak self] in
                guard let self else { return }
                // Its only failures, a scan the service no longer holds or one
                // with no root, mean no retained scan: the refusal below says
                // so and how to recover.
                let retainedState = try? await service.summary(scan).state
                // A destination that doesn't round-trip ends the run before
                // any item; a repaired copy would name a different folder.
                var refusal: ProductMessage?
                if !destinationIsRepresentable {
                    refusal = ProductMessage(.operation_invalid_name)
                } else if !GatheredSessionState.retainedScanAllowsRun(retainedState) {
                    refusal = ProductMessage(.operation_retained_unavailable)
                }
                if let refusal {
                    stateLock.withLock {
                        gatheredSession.finish(run: run, error: refusal)
                    }
                    gatheredDecisions.cancel(run: run)
                    await publish()
                    return
                }
                let inputs = targets.map { value in
                    GatheredOperationInput(id: value.item.id, revalidate: { try await value.target.revalidate() }) { [weak self] in
                        guard let self else { throw CancellationError() }
                        try await value.native.perform(action, destination, { [weak self] kind, name, directory, allowed in
                            guard let self else { throw CancellationError() }
                            return try await gatheredDecisions.request(run: run, kind: kind, name: name,
                                directory: directory, replacementAllowed: allowed,
                                didChange: { [weak self] in self?.refresh() })
                        })
                    }
                }
                _ = await GatheredOperationCoordinator.run(inputs) { [weak self] outcome in
                    guard let self else { return }
                    let accepted = stateLock.withLock {
                        guard scanID == scan, gatheredSession.record(outcome, run: run) else { return false }
                        if outcome.mutated {
                            stale = true; state = "stale"; stateText = ProductMessage(.status_stale).english
                            if staleCause == nil { staleCause = .filesystemOperation }
                        }
                        return true
                    }
                    if accepted && outcome.mutated { await service.filesystemOperationDidMutate(scan) }
                    await publish()
                }
                gatheredDecisions.cancel(run: run)
                stateLock.withLock { gatheredSession.finish(run: run) }
                await publish()
            }
            return true
        }
        if began { refresh() }
    }

    package func shutdown() {
        cancelGatheredOperation()
        callbackLock.withLock {
            callback = nil
            callbackContext = nil
        }
        stateLock.withLock {
            resetRefresh(stopped: true)
            eventTask?.cancel()
            fileTypeTask?.cancel()
            commandTask?.cancel()
            eventTask = nil
            commandTask = nil
        }
    }

    package func start(
        path: String,
        followLinks: Bool,
        crossVolumes: Bool,
        useMFT: Bool = false,
        maximumMFTReadSize: Int = 4_194_304,
        reuseMFTReadBuffer: Bool = true,
        avoidCommonMFTAttributeCopy: Bool = true,
        useContiguousMFTDisplayNameDecoding: Bool = true,
        collectMFTTreeStoreAttribution: Bool = false,
        useSingleProbeNameInterning: Bool = true,
        collectMFTEdgeAttribution: Bool = false,
        pathIsRepresentable: Bool = true,
        mftPathUTF16: [UInt16]? = nil
    ) {
        guard !stateLock.withLock({ gatheredSession.running }) else { return }
        clearGathered(publishChange: false, resetMode: true)
        stateLock.withLock {
            resetRefresh()
            productSession.apply(.resetScan(nil))
            synchronizeTreeNavigation()
            aggregateExpansion.close()
            resetFileTypeState()
            // Starts run one at a time. A superseded start must finish with
            // the service before this one asks it to replace the held scan.
            startGeneration &+= 1
            let generation = startGeneration
            startPending = true
            folderRescan = nil
            rescannedRevision = Revision(rawValue: 0)
            let prior = commandTask
            prior?.cancel()
            commandTask = Task { [weak self] in
                await prior?.value
                await self?.startAsync(
                    generation: generation,
                    path: path,
                    followLinks: followLinks,
                    crossVolumes: crossVolumes,
                    useMFT: useMFT,
                    maximumMFTReadSize: maximumMFTReadSize,
                    reuseMFTReadBuffer: reuseMFTReadBuffer,
                    avoidCommonMFTAttributeCopy:
                        avoidCommonMFTAttributeCopy,
                    useContiguousMFTDisplayNameDecoding:
                        useContiguousMFTDisplayNameDecoding,
                    collectMFTTreeStoreAttribution:
                        collectMFTTreeStoreAttribution,
                    useSingleProbeNameInterning:
                        useSingleProbeNameInterning,
                    collectMFTEdgeAttribution:
                        collectMFTEdgeAttribution,
                    pathIsRepresentable: pathIsRepresentable,
                    mftPathUTF16: mftPathUTF16
                )
            }
        }
    }

    /// Reads the open folder again and puts what is there now in place of its
    /// contents in the results. Returns false when no folder is
    /// open, at the root or without results: the host then starts its scan
    /// again, in the session lifetime every start takes. The earlier results, focus and history stay
    /// throughout. While it runs the state and progress are a scan's; then the
    /// state is the results' own again. Cancelled or failed, everything is as
    /// before, and a failure leaves its reason as the session's error.
    package func rescanOpenFolder(followLinks: Bool, crossVolumes: Bool) -> Bool {
        let folderIsOpen = stateLock.withLock { () -> Bool in
            guard ScanActionEligibility(phase: .init(bridgeState: state), hasRoot: !rootPath.isEmpty,
                                        gathering: gatheredSession.running).rescan else { return true }
            guard let scan = scanID, focusedNode.rawValue != 0 else { return false }
            folderRescanToken &+= 1
            let rescan = FolderRescan(folder: focusedNode, token: folderRescanToken, state: state,
                stateText: stateText, progress: progress, elapsedTime: elapsedTime, issueDetails: issueDetails,
                lastError: lastError, stale: stale ? (staleCause, Revision(rawValue: 0)) : nil)
            folderRescan = rescan
            startPending = true
            state = "scanning"
            stateText = ProductMessage(.bridge_scanning).english
            progress = ScanProgress(discoveredNodes: 1, completedContainers: 0, pendingContainers: 1,
                                    knownBytes: 0, issueCount: 0)
            progressPhase = "scan"
            progressTotalNodes = 0
            progressTotalBytes = 0
            issueDetails = ScanIssueDetails()
            elapsedTime.start(at: DispatchTime.now().uptimeNanoseconds)
            lastError = nil
            stale = false
            staleCause = nil
            cancelRequested = false
            let root = scanRoot
            let prior = commandTask
            commandTask = Task { [weak self] in
                await prior?.value
                await self?.rescanFolder(rescan, of: scan, root: root,
                                         followLinks: followLinks, crossVolumes: crossVolumes)
            }
            return true
        }
        if folderIsOpen { refresh() }
        return folderIsOpen
    }

    private func rescanFolder(_ rescan: FolderRescan, of scan: ScanID, root: String,
                              followLinks: Bool, crossVolumes: Bool) async {
        var failure: (any Error)?
        do {
            try Task.checkCancellation()
            let target = try await service.unverifiedTarget(scan: scan, node: rescan.folder)
            guard let path = try environment.inspectionPath(target, root, rescan.folder) else {
                throw QueryError.inspectionTargetUnavailable
            }
            let handle = try await service.rescanFolder(rescan.folder, of: scan, ScanRequest(
                root: try environment.scanRoot(path),
                linkPolicy: followLinks ? .followWithinRoot : .doNotFollow,
                mountPolicy: crossVolumes ? .crossMountedVolumes : .stayInRootScope,
                measuresStageTimings: false
            ))
            stateLock.withLock { if folderRescan?.token == rescan.token { startPending = false } }
            // Cancelling this task, as a new start or shutdown does and as
            // Cancel does before the scan has started, ends the stream.
            var ended = false
            if !Task.isCancelled {
                events: for await event in handle.events {
                    switch event {
                    case let .started(value): await showProgress(value.progress, of: rescan)
                    case let .changed(value): await showProgress(value.progress, of: rescan)
                    case .finished:
                        ended = true
                        await finishFolderRescan(rescan, of: scan)
                        return
                    case .cancelled:
                        ended = true
                        break events
                    case let .failed(value):
                        ended = true
                        failure = value.error
                        break events
                    case .snapshotInvalidated: break
                    }
                }
            }
            if !ended { await service.cancelScanAndWait(handle.id) }
        } catch is CancellationError {
        } catch {
            failure = error
        }
        let restored = stateLock.withLock {
            guard folderRescan?.token == rescan.token, let earlier = folderRescan else { return false }
            folderRescan = nil
            startPending = false
            cancelRequested = false
            progress = earlier.progress
            elapsedTime = earlier.elapsedTime
            issueDetails = earlier.issueDetails
            lastError = failure.map { (String(describing: $0), ProductMessage(error: $0)) } ?? earlier.lastError
            stale = earlier.stale != nil
            staleCause = earlier.stale?.cause
            state = stale ? "stale" : earlier.state
            stateText = stale ? ProductMessage(.status_stale).english : earlier.stateText
            return true
        }
        if restored { await publish() }
    }

    private func showProgress(_ value: ScanProgress, of rescan: FolderRescan) async {
        let current = stateLock.withLock {
            guard folderRescan?.token == rescan.token else { return false }
            progress = value
            return true
        }
        if current { _ = scheduleRefresh(.progress(nodes: value.discoveredNodes)) }
    }

    /// The results now hold the folder's new contents: keeps of the session
    /// what still names something in them.
    private func finishFolderRescan(_ rescan: FolderRescan, of scan: ScanID) async {
        while true {
            // Navigation goes on meanwhile: look up again what it added.
            let named = stateLock.withLock {
                navigation.nodes.union(gatheredSession.collection.items.map(\.id))
                    .union(gatheredSession.mutated.items.map(\.id))
            }
            // Its only failure is a scan the service no longer holds, which a
            // newer start has replaced: the check below ends this one.
            guard let overview = try? await service.overview(scan),
                  let known = try? await service.sizes(of: named, in: scan) else { return }
            let applied = stateLock.withLock { () -> Bool in
                guard folderRescan?.token == rescan.token, let earlier = folderRescan else { return true }
                guard navigation.nodes.isSubset(of: named),
                      gatheredSession.collection.items.allSatisfy({ named.contains($0.id) }) else { return false }
                folderRescan = nil
                startPending = false
                cancelRequested = false
                rescannedRevision = overview.summary.revision
                gatheredSession.leave(folder: rescan.folder, bytes: known) { gatheredTargets[$0] = nil }
                var kept = navigation
                kept.retain(Set(known.keys), rescanned: rescan.folder)
                if kept.focus != navigation.focus {
                    fileTypes.invalidateScope()
                    aggregateExpansion.close()
                }
                navigation = kept
                validatedInspectionNode = nil
                validatedInspectionPath = nil
                // It described the one scan that measured everything shown.
                nativePerformance = nil
                performance = nil
                progress = overview.progress
                issueDetails = ScanIssueDetails(warnings: overview.warnings)
                elapsedTime.finish(at: DispatchTime.now().uptimeNanoseconds)
                stale = overview.summary.state == .stale
                staleCause = overview.staleCause
                if let later = earlier.stale, later.revision > overview.summary.revision {
                    stale = true
                    staleCause = later.cause
                }
                lastError = nil
                if stale {
                    state = "stale"
                    stateText = ProductMessage(.status_stale).english
                } else if overview.summary.state == .completed {
                    state = "complete"
                    stateText = overview.progress.issueCount == 0 ? ProductMessage(.bridge_complete).english
                        : ProductMessage(.bridge_complete_issues).english
                } else {
                    state = earlier.state
                    stateText = earlier.stateText
                    lastError = earlier.lastError
                }
                return true
            }
            if applied { break }
        }
        await publish()
    }

    package func cancel() {
        let result: (ScanID?, Bool) = stateLock.withLock {
            guard !cancelRequested, ScanActionEligibility(phase: .init(bridgeState: state), hasRoot: !rootPath.isEmpty).cancel else {
                return (nil, false)
            }
            cancelRequested = true
            state = "cancelling"
            stateText = ProductMessage(.bridge_cancelling).english
            // A start that has not installed its scan yet, an MFT preparation
            // or one waiting for the running scan to end, is cancelled
            // itself; that scan is already being replaced.
            if startPending {
                commandTask?.cancel()
                return (nil, true)
            }
            return (scanID, true)
        }
        guard result.1 else { return }
        // A folder rescan's earlier results stay shown.
        if stateLock.withLock({ folderRescan != nil }) { refresh() } else { emitEmptySnapshot() }
        if let id = result.0 {
            Task { [service] in await service.cancelScan(id) }
        }
    }

    package func select(_ rawID: UInt32, activate: Bool) {
        let id = NodeID(rawValue: rawID)
        // The selection already held changes nothing and publishes nothing;
        // an activation still runs.
        let (context, changed) = stateLock.withLock {
            let changed = selectedNode != id
            if changed { selectedNode = id }
            return (navigation.context, changed)
        }
        guard activate else {
            if changed { refresh() }
            return
        }
        Task { [weak self] in await self?.activate(id, context: context) }
    }

    package func clearSelection() {
        stateLock.withLock { selectedNode = nil }
        refresh()
    }

    package func navigate(_ rawID: UInt32) {
        navigate(to: NodeID(rawValue: rawID), retainingSelection: nil)
    }

    private func updateNavigation(_ command: ProductSession.Command) {
        let changed = stateLock.withLock {
            guard productSession.apply(command) == .navigationChanged else { return false }
            synchronizeTreeNavigation()
            fileTypes.invalidateScope()
            aggregateExpansion.close()
            return true
        }
        if changed { refresh() }
    }
    package func goBack() { updateNavigation(.back) }
    package func goForward() { updateNavigation(.forward) }
    package func goToParent() { updateNavigation(.parent) }

    package func setSortAscending(_ ascending: Bool) {
        let changed: Bool = stateLock.withLock {
            guard productSession.apply(.setRankedSort(ascending ? .smallestFirst : .largestFirst))
                    == .refreshRankedItems else { return false }
            // A running projection queried its rows in the previous order.
            // Supersede it, so that no snapshot pairs them with this one.
            publicationSequence &+= 1
            return true
        }
        if changed { refresh() }
    }

    package func setFileTypeMode(_ enabled: Bool) {
        stateLock.withLock {
            guard productSession.apply(.setResultsMode(enabled ? .fileType : .rankedItems))
                    == .resultsModeChanged else { return }
            fileTypes.setEnabled(productSession.resultsMode == .fileType)
            aggregateExpansion.close()
        }
        // Always publish. A delayed native snapshot can momentarily restore an
        // older selector value after the bridge already accepted this mode;
        // an idempotent request must reconcile that UI instead of leaving its
        // local computing placeholder unresolved.
        refresh()
    }

    package func showFileTypeGroup(_ type: String, page: Int) {
        // The page already shown, with no synthetic selection to clear, or a
        // refused one changes nothing and publishes nothing.
        let changed = stateLock.withLock {
            let version = fileTypes.version, selection = selectedNode
            func show() {
                guard fileTypes.select(type: type, page: page) else { return }
                // Filesystem selection is independent of the type page; only a
                // selected synthetic graph node (at or above the base) is cleared.
                if let selected = selectedNode, let base = fileTypes.index?.syntheticBase,
                   selected.rawValue < base { return }
                selectedNode = nil
            }
            show()
            return fileTypes.version != version || selectedNode != selection
        }
        if changed { refresh() }
    }

    package func setTreeWorkspaceEnabled(_ enabled: Bool) {
        stateLock.withLock {
            treeWorkspaceEnabled = enabled
            fileTypes.setWorkspaceEnabled(enabled)
            // Cancel outstanding tree work on chart changes without altering
            // Sunburst navigation/grouping or losing same-scan expansion.
            treeWorkspace.cancelRequests()
        }
        refresh()
    }

    package func emphasizeFileType(_ type: String?, generation: UInt64) -> Bool {
        // A repeated key is accepted and changes nothing, so it publishes
        // nothing.
        let (accepted, changed) = stateLock.withLock {
            let version = fileTypes.version
            return (fileTypes.emphasize(type: type, generation: generation), fileTypes.version != version)
        }
        if changed { refresh() }
        return accepted
    }

    package func treeCommand(_ command: Int32, node: UInt32, ascending: Bool, generation: UInt64) -> Bool {
        // An accepted command that changes nothing (the selection held, an
        // unchanged expansion or sort) publishes nothing; every change of
        // the tree, its selection included, advances its version.
        let (accepted, changed) = stateLock.withLock {
            let version = treeWorkspace.version
            let accepted = { () -> Bool in
                guard treeWorkspaceEnabled, let context = treeWorkspace.context,
                      context.generation == generation, context.revision.rawValue > 0 else { return false }
                let id = NodeID(rawValue: node)
                switch command {
                case 0, 1: return treeWorkspace.setExpanded(id, command == 1, context: context)
                case 2:
                    if selectedNode != id { selectedNode = id }
                    return true
                case 3: selectedNode = nil; return true
                case 7:
                    productSession.apply(.click(id))
                    synchronizeTreeNavigation()
                    return true
                case 4, 5, 6:
                    let field: TreeSortField = command == 4 ? .name : command == 5 ? .size : .percentOfParent
                    return treeWorkspace.setSort(TreeSortDescriptor(field, ascending: ascending), context: context)
                default: return false
                }
            }()
            return (accepted, treeWorkspace.version != version)
        }
        if changed { refresh() }
        return accepted
    }

    package func treeQuery(node: UInt32, next: Bool, reveal: Bool, generation: UInt64, request: UInt64,
                   callback completion: @escaping SnapshotCallback, context: UnsafeMutableRawPointer?,
                   automatically: Bool = false) -> Bool {
        let pending = stateLock.withLock { () -> (TreeChildrenRequest?, TreeRevealRequest?)? in
            guard treeWorkspaceEnabled, let scope = treeWorkspace.context,
                  scope.generation == generation, scope.revision.rawValue > 0 else { return nil }
            if reveal {
                guard let value = treeWorkspace.requestReveal(context: scope, automatically: automatically) else { return nil }
                return (nil, value)
            }
            guard let value = treeWorkspace.requestChildren(parent: NodeID(rawValue: node), next: next,
                                                            context: scope) else { return nil }
            return (value, nil)
        }
        guard let pending else { return false }
        let resultCallback = InspectionCompletion(callback: completion, context: context)
        Task { [weak self] in
            guard let self else { return }
            var page: TreeChildrenPage?
            var path: TreeAncestorPath?
            var failure: (any Error)?
            do {
                if let value = pending.0 { page = try await service.treeChildren(value.query) }
                if let value = pending.1 {
                    path = try await service.treeAncestors(scan: value.context.scan, root: value.context.root,
                        node: value.node, expectedRevision: value.context.revision)
                }
            } catch { failure = error }
            // A selection that is no scan node, a Smaller Objects or file-type
            // group, has no tree row to reveal; that is not a failure to show
            // (as macOS's tree). Nor is a selection outside the
            // view's root, the only case treeAncestors reports invalidQuery.
            if pending.1 != nil, let error = failure as? QueryError,
               error == .unknownNode || error == .invalidQuery { failure = nil }
            // Nor is a page or reveal at a revision the scan has moved past
            // by ending (the result changed; while it runs it serves its
            // newest state): the scan's next result reloads the
            // tree, so the reply carries neither rows nor an error.
            if let error = failure as? QueryError,
               error == .querySnapshotExpired || error == .unavailableRevision { failure = nil }
            // Serialize acceptance and delivery with teardown; callback bytes are
            // borrowed. No rejected/superseded reply reaches the native model.
            callbackLock.withLock {
                guard callback != nil else { return }
                let reply = stateLock.withLock { () -> BridgeTreeReply? in
                    guard treeWorkspaceEnabled else { return nil }
                    let accepted: Bool
                    if let value = pending.0 {
                        accepted = page.map { treeWorkspace.complete(value, page: $0) } ?? treeWorkspace.fail(value)
                    } else if let value = pending.1 {
                        accepted = path.map { treeWorkspace.complete(value, path: $0) } ?? treeWorkspace.fail(value)
                    } else { return nil }
                    guard accepted, let workspace = BridgeTreeWorkspace(treeWorkspace) else { return nil }
                    return BridgeTreeReply(request: String(request), workspace: workspace,
                        parent: page.map { BridgeTreeRow($0.parent) },
                        rows: (page?.items ?? path?.items ?? []).map(BridgeTreeRow.init),
                        totalCount: page?.totalCount, hasNext: page?.nextCursor != nil,
                        reveal: reveal, error: failure.map { String(describing: $0) },
                        errorMessage: failure.map { ProductMessage(reveal ? .tree_reveal_failed : .tree_failed_detail,
                            messages: ["detail": ProductMessage(error: $0)]) })
                }
                guard let reply else { return }
                deliver(reply, to: resultCallback) { error in
                    BridgeTreeReply(request: reply.request, workspace: reply.workspace, parent: nil, rows: [],
                        totalCount: nil, hasNext: false, reveal: reveal, error: String(describing: error),
                        errorMessage: ProductMessage(reveal ? .tree_reveal_failed : .tree_failed_detail,
                            messages: ["detail": ProductMessage(error: error)]))
                }
            }
        }
        return true
    }

    /// Hands `reply` to its waiting caller; the caller holds callbackLock. An
    /// encoding failure, a programming error, is reported as the session's
    /// error, as a failed activation is, and the caller gets `failed`, the
    /// reply's failed form, in its place.
    private func deliver(_ reply: some Encodable, to completion: InspectionCompletion,
                         failed: ((any Error) -> any Encodable)? = nil) {
        do {
            if failed != nil, let replyEncodingFault { throw replyEncodingFault }
            let data = try replyEncoder.encode(reply)
            data.withUnsafeBytes { bytes in
                completion.callback(completion.context, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count)
            }
        } catch {
            stateLock.withLock { lastError = (String(describing: error), ProductMessage(error: error)) }
            refresh()
            if let failed { deliver(failed(error), to: completion) }
        }
    }

    /// The ancestors of a tree item, for its actions or details, and the
    /// failure to report. A selection that is no scan node (a Smaller Objects
    /// or file-type group) has none, and a result the scan has moved past by
    /// ending is reloaded by its next result; neither is a failure to show, as
    /// for the tree's reveal.
    private func itemAncestors(_ id: NodeID, scope: TreeWorkspaceContext) async
        -> (path: TreeAncestorPath?, failure: (any Error)?) {
        do {
            return (try await service.treeAncestors(scan: scope.scan, root: NodeID(rawValue: 0),
                node: id, expectedRevision: scope.revision), nil)
        } catch let error as QueryError
            where [QueryError.unknownNode, .querySnapshotExpired, .unavailableRevision].contains(error) {
            return (nil, nil)
        } catch {
            return (nil, error)
        }
    }

    package func treeItemActions(node: UInt32, generation: UInt64, request: UInt64,
                         callback completion: @escaping SnapshotCallback, context: UnsafeMutableRawPointer?) -> Bool {
        let id = NodeID(rawValue: node)
        let scope = stateLock.withLock { () -> TreeWorkspaceContext? in
            guard treeWorkspaceEnabled, let scope = treeWorkspace.context,
                  scope.generation == generation, selectedNode == id,
                  navigation.focus == scope.root else { return nil }
            return scope
        }
        guard let scope else { return false }
        let resultCallback = InspectionCompletion(callback: completion, context: context)
        Task { [weak self] in
            guard let self else { return }
            let (path, failure) = await itemAncestors(id, scope: scope)
            callbackLock.withLock {
                guard callback != nil else { return }
                let reply = stateLock.withLock { () -> BridgeTreeItemActions? in
                    guard treeWorkspaceEnabled, treeWorkspace.context == scope,
                          scanID == scope.scan, navigation.focus == scope.root, selectedNode == id,
                          let workspace = BridgeTreeWorkspace(treeWorkspace) else { return nil }
                    // The reply carries no actions; the session's error says why.
                    if let failure { lastError = (String(describing: failure), ProductMessage(error: failure)) }
                    let value = path.flatMap {
                        TreeItemActions(path: $0, context: scope,
                            collection: gatheredSession.collection, gathering: gatheredSession.running)
                    }
                    return BridgeTreeItemActions(request: String(request), workspace: workspace,
                        node: node, flags: value?.actions.flags ?? 0, openView: value?.openView ?? false,
                        item: value == nil ? nil : path?.items.last.map(BridgeTreeRow.init))
                }
                guard let reply else { return }
                if failure != nil { refresh() }
                deliver(reply, to: resultCallback) { _ in
                    BridgeTreeItemActions(request: reply.request, workspace: reply.workspace, node: node,
                        flags: 0, openView: false, item: nil)
                }
            }
        }
        return true
    }

    package func treeItemDetails(node: UInt32, generation: UInt64, request: UInt64,
                         callback completion: @escaping SnapshotCallback, context: UnsafeMutableRawPointer?) -> Bool {
        let id = NodeID(rawValue: node)
        let scope = stateLock.withLock { () -> TreeWorkspaceContext? in
            guard treeWorkspaceEnabled, let scope = treeWorkspace.context,
                  scope.generation == generation, navigation.focus == scope.root else { return nil }
            return scope
        }
        guard let scope else { return false }
        let resultCallback = InspectionCompletion(callback: completion, context: context)
        Task { [weak self] in
            guard let self else { return }
            let (path, failure) = await itemAncestors(id, scope: scope)
            callbackLock.withLock {
                guard callback != nil else { return }
                let reply = stateLock.withLock { () -> BridgeTreeItemDetails? in
                    guard treeWorkspaceEnabled, treeWorkspace.context == scope,
                          scanID == scope.scan, navigation.focus == scope.root,
                          let workspace = BridgeTreeWorkspace(treeWorkspace) else { return nil }
                    // The reply carries no path; the session's error says why.
                    if let failure { lastError = (String(describing: failure), ProductMessage(error: failure)) }
                    let value = path.flatMap { TreeItemDetails(path: $0, context: scope) }
                    let separator = environment.pathSeparator
                    return BridgeTreeItemDetails(request: String(request), workspace: workspace, node: node,
                        path: value?.displayPath(root: scanRoot, separator: separator),
                        item: value.map { BridgeTreeRow($0.row) })
                }
                guard let reply else { return }
                if failure != nil { refresh() }
                deliver(reply, to: resultCallback) { _ in
                    BridgeTreeItemDetails(request: reply.request, workspace: reply.workspace, node: node,
                        path: nil, item: nil)
                }
            }
        }
        return true
    }

    package func validateInspection(_ rawID: UInt32) {
        Task { [weak self] in
            await self?.validateInspectionAsync(NodeID(rawValue: rawID))
        }
    }

    // Request-scoped completion avoids interpreting an older snapshot's sticky
    // validatedInspectionNode as a fresh authorization for the same item.
    package func inspect(_ rawID: UInt32, request: UInt64,
                 callback completion: @escaping SnapshotCallback, context: UnsafeMutableRawPointer?) {
        let input = stateLock.withLock { (scanID, scanRoot) }
        let resultCallback = InspectionCompletion(callback: completion, context: context)
        Task { [weak self] in
            guard let self, let scan = input.0 else { return }
            let result: BridgeInspectionResult
            do {
                let path = try await inspectionPath(scan: scan, node: NodeID(rawValue: rawID), root: input.1)
                result = BridgeInspectionResult(request: request, node: rawID, path: path, errorMessage: nil)
            } catch {
                result = BridgeInspectionResult(request: request, node: rawID, path: nil,
                    errorMessage: ProductMessage(.operation_inspect_item, messages: ["detail": ProductMessage(error: error)]))
            }
            callbackLock.withLock {
                guard callback != nil, stateLock.withLock({ scanID == scan }) else { return }
                deliver(result, to: resultCallback) { error in
                    BridgeInspectionResult(request: request, node: rawID, path: nil,
                        errorMessage: ProductMessage(.operation_inspect_item, messages: ["detail": ProductMessage(error: error)]))
                }
            }
        }
    }

    private func startAsync(
        generation: UInt64,
        path: String,
        followLinks: Bool,
        crossVolumes: Bool,
        useMFT: Bool,
        maximumMFTReadSize: Int,
        reuseMFTReadBuffer: Bool,
        avoidCommonMFTAttributeCopy: Bool,
        useContiguousMFTDisplayNameDecoding: Bool,
        collectMFTTreeStoreAttribution: Bool,
        useSingleProbeNameInterning: Bool,
        collectMFTEdgeAttribution: Bool,
        pathIsRepresentable: Bool,
        mftPathUTF16: [UInt16]?
    ) async {
        let replacement = stateLock.withLock { replaceableScan }
        stateLock.withLock {
            nativePerformance = nil
            performance = nil
            issueDetails = ScanIssueDetails()
            elapsedTime.start(at: DispatchTime.now().uptimeNanoseconds)
        }
        do {
            try Task.checkCancellation()
            guard pathIsRepresentable else { throw FrontendUnrepresentablePathError() }
            let preparation: FrontendPreparedScan
            if useMFT {
                // An MFT request never falls back to the ordinary scanner: the
                // presented method must be the one that measured the result.
                guard let prepareMFT = environment.prepareMFT else {
                    throw FrontendMFTUnavailableError()
                }
                try environment.validateMFTOptions(followLinks, crossVolumes)
                let held: ScanID? = try stateLock.withLock {
                    // A superseded start must not present its MFT preparation.
                    guard generation == startGeneration else { throw CancellationError() }
                    // The earlier scan is not presented under this root.
                    let held = detachPresentedScanLocked()
                    rootPath = path
                    rootName = Self.displayName(for: path)
                    metric = .allocatedBytes
                    progress = ScanProgress(
                        discoveredNodes: 0,
                        completedContainers: 0,
                        pendingContainers: 1,
                        knownBytes: 0,
                        issueCount: 0
                    )
                    state = "scanning"
                    stateText = ProductMessage(.bridge_mft_reading).english
                    lastError = nil
                    stale = false
                    staleCause = nil
                    cancelRequested = false
                    mftPreparing = true
                    progressPhase = "mft"
                    progressTotalNodes = 0
                    progressTotalBytes = 0
                    lastMFTProgressEmission = 0
                    nativePerformance = nil
                    performance = nil
                    return held
                }
                emitEmptySnapshot()
                // A still-running earlier scan would read on through the
                // preparation, then make the service refuse this start.
                if let held { await service.cancelScanAndWait(held) }
                try Task.checkCancellation()
                preparation = try prepareMFT(FrontendMFTOptions(
                    path: path, maximumReadSize: maximumMFTReadSize,
                    reusesReadBuffer: reuseMFTReadBuffer,
                    avoidsCommonAttributeCopy: avoidCommonMFTAttributeCopy,
                    usesContiguousDisplayNameDecoding: useContiguousMFTDisplayNameDecoding,
                    collectTreeStoreAttribution: collectMFTTreeStoreAttribution,
                    useSingleProbeNameInterning: useSingleProbeNameInterning,
                    collectEdgeAttribution: collectMFTEdgeAttribution, pathUTF16: mftPathUTF16), { [weak self] update in
                        self?.updatePreparation(update)
                    })
                stateLock.withLock { nativePerformance = preparation.performance }
                try Task.checkCancellation()
            } else {
                // A still-running earlier scan would make the service refuse
                // this start; it is replaced, as an MFT start replaces it.
                if let replacement { await service.cancelScanAndWait(replacement) }
                try Task.checkCancellation()
                preparation = FrontendPreparedScan(root: try environment.scanRoot(path))
            }
            let request = ScanRequest(
                root: preparation.root,
                linkPolicy: followLinks ? .followWithinRoot : .doNotFollow,
                mountPolicy: crossVolumes ? .crossMountedVolumes : .stayInRootScope,
                metadata: [],
                progress: ProgressPolicy(),
                // Only a native preparation's performance (Windows MFT) shows
                // the stages.
                measuresStageTimings: preparation.performance != nil
            )
            let treeStoreAttribution = preparation.treeStoreAttribution
            let handle: ScanHandle
            if let treeStoreAttribution {
                handle = try await service.startScan(
                    request,
                    replacing: replacement,
                    treeStoreInsertionAttribution:
                        treeStoreAttribution
                )
            } else {
                handle = try await service.startScan(
                    request,
                    replacing: replacement
                )
            }
            let superseded = try stateLock.withLock {
                replaceableScan = handle.id
                guard generation == startGeneration else {
                    // The service replaced the presented scan's retained result
                    // with this one, which the newer start will replace in turn.
                    eventTask?.cancel(); eventTask = nil
                    scanID = nil
                    scanRoot = ""
                    return true
                }
                // A Cancel that came while the service started this scan is
                // not lost to the install; cancel() checks under this lock.
                // The catch cancels the scan, which replaceableScan now holds.
                try Task.checkCancellation()
                startPending = false
                eventTask?.cancel()
                scanID = handle.id
                scanRoot = path
                initialVolumeStatistics = handle.initialVolumeStatistics
                aggregateExpansion = AggregateExpansion()
                productSession.apply(.resetScan(handle.id))
                synchronizeTreeNavigation()
                validatedInspectionNode = nil
                validatedInspectionPath = nil
                resetFileTypeState()
                rootPath = path
                rootName = Self.displayName(for: path)
                progress = ScanProgress(
                    discoveredNodes: 1,
                    completedContainers: 0,
                    pendingContainers: 1,
                    knownBytes: 0,
                    issueCount: 0
                )
                state = "scanning"
                stateText = ProductMessage(.bridge_scanning).english
                lastError = nil
                stale = false
                staleCause = nil
                cancelRequested = false
                mftPreparing = false
                progressPhase = "scan"
                progressTotalNodes = 0
                progressTotalBytes = 0
                // Hold the session only while handling an event; cancellation
                // ends the wait for one that may never come.
                eventTask = Task { [weak self, events = handle.events] in
                    for await event in events {
                        guard let self, !Task.isCancelled else { return }
                        await consume(event, generation: generation)
                    }
                }
                return false
            }
            if superseded { await service.cancelScanAndWait(handle.id) }
            // The event consumer publishes the queued .started event. A second
            // startup publication races that stream and can deliver revision 1
            // after a newer progressive snapshot on a fast native host.
        } catch is CancellationError {
            guard isCurrentStart(generation) else { return }
            let held = stateLock.withLock {
                mftPreparing = false
                startPending = false
                // As a failed start, a cancelled one describes its own root.
                rootPath = path
                rootName = Self.displayName(for: path)
                state = "cancelled"
                elapsedTime.finish(at: DispatchTime.now().uptimeNanoseconds)
                stateText = ProductMessage(.bridge_cancelled).english
                cancelRequested = false
                return detachPresentedScanLocked()
            }
            emitEmptySnapshot()
            if let held { await service.cancelScanAndWait(held) }
        } catch {
            guard isCurrentStart(generation) else { return }
            let held = stateLock.withLock {
                mftPreparing = false
                startPending = false
                // Root authorization can fail before a ScanHandle exists.
                // Retain the attempted root so shared Rescan eligibility and
                // native failure presentation still describe that request.
                rootPath = path
                rootName = Self.displayName(for: path)
                state = "failed"
                elapsedTime.finish(at: DispatchTime.now().uptimeNanoseconds)
                stateText = ProductMessage(.bridge_failed).english
                lastError = (String(describing: error), ProductMessage(error: error))
                return detachPresentedScanLocked()
            }
            emitEmptySnapshot()
            if let held { await service.cancelScanAndWait(held) }
        }
    }

    // Called under stateLock when a start ends without installing a scan. The
    // earlier scan's results must not be presented under the attempted root,
    // and its later events must not change this start's state. The service
    // still holds it, so replaceableScan stays for the next start's
    // replacement. Returns it so a still-running scan can be cancelled; the
    // command task waits for that, so a following start is not rejected.
    private func detachPresentedScanLocked() -> ScanID? {
        eventTask?.cancel(); eventTask = nil
        scanID = nil
        scanRoot = ""
        initialVolumeStatistics = nil
        aggregateExpansion.close()
        validatedInspectionNode = nil
        validatedInspectionPath = nil
        heldPresentation = nil
        return replaceableScan
    }

    private func isCurrentStart(_ generation: UInt64) -> Bool {
        stateLock.withLock { generation == startGeneration }
    }

    private func updatePreparation(_ update: FrontendPreparationUpdate) {
        switch update {
        case let .stage(phase, text): setMFTPreparationStage(phase: phase, text: text)
        case let .progress(parsedRecords, logicalBytes, totalBytes, totalRecords):
            updateMFTProgress(parsedRecords: parsedRecords, logicalBytes: logicalBytes,
                              totalBytes: totalBytes, totalRecords: totalRecords)
        }
    }

    private func updateMFTProgress(parsedRecords: UInt64, logicalBytes: UInt64,
                                   totalBytes: UInt64, totalRecords: UInt64) {
        let shouldEmit: Bool = stateLock.withLock {
            guard mftPreparing else { return false }
            // Read under the lock: an overlapping preparation's later timestamp
            // must not be stored between this read and the comparison.
            let now = DispatchTime.now().uptimeNanoseconds
            progress = ScanProgress(
                discoveredNodes: parsedRecords,
                completedContainers: 0,
                pendingContainers: 1,
                knownBytes: logicalBytes,
                issueCount: 0
            )
            progressTotalBytes = totalBytes
            progressTotalNodes = totalRecords
            if totalBytes > 0 {
                let percent = min(
                    100,
                    logicalBytes * 100 / totalBytes
                )
                stateText = ProductMessage(.bridge_mft_progress, arguments: ["percent": String(percent)]).english
            }
            let final = totalBytes > 0 &&
                logicalBytes >= totalBytes
            guard Self.mftProgressIsDue(now: now, last: lastMFTProgressEmission, final: final) else {
                return false
            }
            lastMFTProgressEmission = now
            return true
        }
        if shouldEmit { emitEmptySnapshot() }
    }

    /// MFT progress publishes at most every 100 ms, and always for the first
    /// and final update. A `last` later than `now` is not due; it never traps.
    package static func mftProgressIsDue(now: UInt64, last: UInt64, final: Bool) -> Bool {
        final || last == 0 || (now >= last && now - last >= 100_000_000)
    }

    private func setMFTPreparationStage(phase: String, text: String) {
        stateLock.withLock {
            guard mftPreparing else { return }
            progressPhase = phase
            stateText = text
        }
        emitEmptySnapshot()
    }

    private func consume(_ event: ScanEvent, generation: UInt64) async {
        let current = stateLock.withLock {
            // An accepted start retires the earlier scan's events, including
            // one already taken from the stream when its consumer is cancelled.
            guard generation == startGeneration else { return false }
            if case let .snapshotInvalidated(value) = event {
                guard value.revision > rescannedRevision else { return false }
                if let earlier = folderRescan {
                    folderRescan?.stale = (earlier.stale?.cause ?? value.cause, value.revision)
                    return false
                }
            }
            issueDetails.consume(event)
            switch event {
            case let .started(value):
                metric = value.metric
                progress = value.progress
                state = "scanning"
                stateText = ProductMessage(.bridge_scanning).english
            case let .changed(value):
                progress = value.progress
            case let .finished(value):
                progress = value.progress
                state = "complete"
                elapsedTime.finish(at: DispatchTime.now().uptimeNanoseconds)
                stateText = value.warnings.isEmpty ? ProductMessage(.bridge_complete).english : ProductMessage(.bridge_complete_issues).english
                cancelRequested = false
                performance = makePerformance(
                    scanElapsed: value.elapsed,
                    stages: value.stageTimings,
                    presentationProjection: .zero
                )
            case let .cancelled(value):
                progress = value.progress
                state = "cancelled"
                elapsedTime.finish(at: DispatchTime.now().uptimeNanoseconds)
                stateText = ProductMessage(.bridge_cancelled_partial).english
                cancelRequested = false
            case let .failed(value):
                progress = value.progress
                state = "failed"
                elapsedTime.finish(at: DispatchTime.now().uptimeNanoseconds)
                stateText = ProductMessage(.bridge_failed).english
                lastError = (String(describing: value.error), ProductMessage(error: value.error))
                cancelRequested = false
            case let .snapshotInvalidated(value):
                stale = true
                if staleCause == nil { staleCause = value.cause }
                state = "stale"
                elapsedTime.finish(at: DispatchTime.now().uptimeNanoseconds)
                stateText = ProductMessage(.status_stale).english
            }
            return true
        }
        guard current else { return }
        if case .changed = event {
            _ = scheduleRefresh(.progress(nodes: stateLock.withLock { progress.discoveredNodes }))
        } else {
            await publish()
        }
    }

    package func showAggregatePage(_ id: UInt32, page: Int) {
        // The page already shown, or a close with none open, changes nothing
        // and publishes nothing; its members stay listed.
        let changed = stateLock.withLock {
            let shown = (aggregateExpansion.context, aggregateExpansion.page, aggregateExpansion.state)
            // Opening, paging and closing keep the selection (D6); a member
            // listed on the page being left gives way to its group.
            let group = selectedNode.flatMap { selected in
                aggregateExpansion.members.contains(where: { $0.record.id == selected })
                    ? aggregateExpansion.context?.group.displayID : nil
            }
            if page < 0 { aggregateExpansion.close() }
            else { aggregateExpansion.open(displayID: id, page: page) }
            guard (aggregateExpansion.context, aggregateExpansion.page, aggregateExpansion.state) != shown else { return false }
            if let group { selectedNode = NodeID(rawValue: group) }
            return true
        }
        if changed { refresh() }
    }

    private func activate(_ id: NodeID, context: NavigationContext) async {
        guard stateLock.withLock({ navigation.context == context }), let scan = context.scan else { return }
        if stateLock.withLock({ navigation.context == context && aggregateExpansion.open(displayID: id.rawValue) }) {
            refresh()
            return
        }
        // The graph the last publication made, when it is still the state's.
        if let type = stateLock.withLock({ navigation.context == context && groupsFileTypes
            ? Self.graph(for: fileTypes, held: fileTypeGraph)?.groupTarget(id.rawValue) : nil }) {
            showFileTypeGroup(type, page: 0); return
        }
        do {
            let details = try await service.details(scan: scan, node: id)
            stateLock.withLock {
                if productSession.apply(.activate(id, parent: details.record.parent, kind: details.record.kind, context: context)) == .navigationChanged {
                    synchronizeTreeNavigation()
                    fileTypes.invalidateScope()
                    aggregateExpansion.close()
                }
            }
            refresh()
        } catch {
            let accepted = stateLock.withLock {
                guard navigation.context == context else { return false }
                lastError = (String(describing: error), ProductMessage(error: error))
                return true
            }
            if accepted { refresh() }
        }
    }

    private func inspectionPath(scan: ScanID, node: NodeID, root: String) async throws -> String? {
        let target = try await service.inspectionTarget(scan: scan, node: node)
        try await target.revalidate()
        return try environment.inspectionPath(target, root, node)
    }

    /// `package` so tests can await it.
    package func validateInspectionAsync(_ id: NodeID) async {
        guard let input = stateLock.withLock({ scanID.map { ($0, scanRoot) } }) else { return }
        let scan = input.0
        do {
            let path = try await inspectionPath(scan: scan, node: id, root: input.1)
            // The node and path already validated, with no error to clear,
            // change nothing and publish nothing.
            let changed = stateLock.withLock {
                guard scanID == scan else { return false }
                let shown = (validatedInspectionNode, validatedInspectionPath, lastError == nil)
                validatedInspectionPath = path
                validatedInspectionNode = id
                lastError = nil
                return (validatedInspectionNode, validatedInspectionPath, lastError == nil) != shown
            }
            if changed { await publish() }
        } catch {
            let current = stateLock.withLock {
                guard scanID == scan else { return false }
                validatedInspectionNode = nil; validatedInspectionPath = nil
                return true
            }
            if current { setTransientError(error) }
        }
    }

    package func memoryPressure(critical: Bool) {
        // Evict reproducible scanner caches without immediately rebuilding them
        // through publication. The current scan and visible presentation survive.
        Task { [service] in
            await service.handleMemoryPressure(critical ? .critical : .warning)
        }
    }

    package func snapshotDidBecomeVisible() {
        guard let scan = stateLock.withLock({ scanID }) else { return }
        Task { [weak self] in
            await self?.service.snapshotDidBecomeVisible(scan)
        }
    }

    private func navigate(to id: NodeID, retainingSelection: NodeID?) {
        updateNavigation(.navigate(id, retainingSelection: retainingSelection))
    }

    private func refresh() {
        _ = scheduleRefresh(.immediate)
    }

    private func publish() async {
        await scheduleRefresh(.immediate)?.value
    }

    /// Immediate publications asked for. Tests read it to see that a command
    /// that changes nothing asks for none.
    package var immediateRefreshRequests: Int { stateLock.withLock { immediateRefreshCount } }
    private var immediateRefreshCount = 0

    private func scheduleRefresh(_ request: RefreshScheduler.Request) -> Task<Void, Never>? {
        stateLock.withLock {
            guard !refreshStopped else { return nil }
            if request == .immediate { immediateRefreshCount += 1 }
            if let ticket = refreshScheduler.request(request) {
                refreshTask?.cancel()
                refreshTask = Task { [weak self] in await self?.drainRefresh(ticket) }
            }
            return refreshTask
        }
    }

    private func drainRefresh(_ initial: RefreshTicket) async {
        var next: RefreshTicket? = initial
        while let ticket = next {
            do { if ticket.delay > .zero { try await Task.sleep(for: ticket.delay) } }
            catch { return }
            guard !Task.isCancelled,
                  stateLock.withLock({ refreshScheduler.begin(ticket) }) else { return }
            await projectSnapshot(ticket)
            next = stateLock.withLock {
                guard refreshScheduler.accepts(ticket) else { return nil }
                let value = refreshScheduler.complete(ticket)
                if value == nil { refreshTask = nil }
                return value
            }
        }
    }

    private func projectSnapshot(_ ticket: RefreshTicket) async {
        let captured = stateLock.withLock { () -> (ScanID?, NodeID, NodeID?, Bool, UInt64, NavigationContext, HeldPresentation?)? in
            guard refreshScheduler.accepts(ticket) else { return nil }
            publicationSequence &+= 1
            return (scanID, focusedNode, selectedNode, sortAscending, publicationSequence, navigation.context,
                    reusesProjectionsValue ? heldPresentation : nil)
        }
        guard let input = captured else { return }
        guard let scan = input.0 else {
            emitEmptySnapshot()
            return
        }
        do {
            let page = try await service.presentation(
                scan: scan,
                focusedNode: input.1,
                visibleDepth: environment.presentationDepth,
                listVisibleDepth: environment.presentationDepth == 4 ? 4 : PresentationPolicy.listDepth,
                hierarchySmallObjectFractionThreshold: environment.presentationFraction,
                listPageSize: 1_000,
                listAscending: input.3,
                reusing: input.6?.page
            )
            // The parts made from the page alone hold for the page handed back.
            let reused = input.6.flatMap { $0.page.isSame(as: page) ? $0 : nil }
            let initialFocusChanged = stateLock.withLock {
                if state == "complete",
                   let current = performance,
                   current.presentationProjectionMilliseconds == 0 {
                    performance = current.projecting(page.projectionDuration)
                }
                guard refreshScheduler.accepts(ticket), scanID == scan, publicationSequence == input.4 else { return false }
                guard navigation.focusSoleHomeDirectory(rootPath: scanRoot,
                    complete: state == "complete" && page.summary.state == .completed,
                    directDirectories: fileTypes.enabled ? [] : NavigationState.directDirectoryCandidates(in: page.hierarchy),
                    context: input.5) else { return false }
                fileTypes.invalidateScope()
                aggregateExpansion.close()
                return true
            }
            if initialFocusChanged {
                refresh()
                return
            }
            let catalog = reused?.catalog ?? AggregateCatalog(page: page, hierarchyFraction: environment.presentationFraction)
            let expansion = stateLock.withLock { () -> AggregateExpansion? in
                guard refreshScheduler.accepts(ticket), scanID == scan, focusedNode == input.1, publicationSequence == input.4 else { return nil }
                aggregateExpansion.update(catalog, enabled: listMode == "ranked")
                return aggregateExpansion
            }
            guard let expansion else { return }
            let projection = reused?.projection ?? VisualizationProjector.make(from: page.hierarchy)
            let fileTypeScope = reused?.fileTypeScope ?? FileTypeScope(scan: scan, root: projection.focusedNode,
                revision: projection.revision, representedNodes: projection.items.compactMap {
                    item -> NodeID? in
                    if case let .node(source) = item.source {
                        return source.record.id
                    }
                    return nil
                }, requiresIndex: groupsFileTypes)
            // One acquisition: the file-type request, the breadcrumbs, then the
            // values the snapshot shows, the gathered ones included, and the
            // type graph held.
            let (fileTypeRequest, fileTypeView, groupingActive, stateValues, gatheredValues, heldGraph, omitsUnread) = stateLock.withLock {
                var request: FileTypeRequest?
                if refreshScheduler.accepts(ticket), scanID == scan, focusedNode == input.1, publicationSequence == input.4 {
                    treeWorkspace.synchronize(scan: scan, root: projection.focusedNode,
                        revision: projection.revision, selection: selectedNode)
                    fileTypes.synchronize(fileTypeScope, scanState: page.summary.state)
                    request = fileTypes.takeRequest()
                }
                _ = navigation.updateBreadcrumbs(projection.breadcrumbs.map { $0.record.id }, context: input.5)
                let fileTypeView = fileTypes
                return (request, fileTypeView, groupsFileTypes, (
                    state, stateText, lastError, rootName, metric, progress,
                    selectedNode, sortAscending, stale, elapsedTime.milliseconds(at: DispatchTime.now().uptimeNanoseconds),
                    navigation.canGoBack, navigation.canGoForward, validatedInspectionNode,
                    progressPhase, progressTotalNodes, progressTotalBytes,
                    performance, fileTypeView.enabled ? "fileType" : "ranked", fileTypeView.phase.rawValue, fileTypeView.error?.english,
                    fileTypeView.histogram, fileTypeView.error, issueDetails,
                    gatheredSession.running, navigation.canGoToParent
                ), (gatheredSession.collection, gatheredSession.mutated, gatheredSnapshotLocked()),
                reusesProjectionsValue ? fileTypeGraph : nil, omitsUnreadTypeDataValue)
            }
            // The type graph, once for every reader below, and only when what
            // it reads changed since the graph held.
            let graphKey = FileTypeGraphKey(fileTypeView)
            let typeGraph = Self.graph(for: fileTypeView, held: heldGraph)
            let chartItems = reused?.visualization ?? projection.items.map { item -> BridgeVisualizationItem in
                switch item.source {
                case let .node(source):
                    return BridgeVisualizationItem(
                        id: item.id.rawValue,
                        parent: item.parent?.rawValue,
                        name: source.displayName,
                        kind: Self.kindName(source.record.kind),
                        depth: item.depth,
                        branch: item.branchIndex,
                        ancestry: item.ancestry.map(\.rawValue),
                        bytes: item.weight,
                        incomplete: item.isIncomplete,
                        hiddenDepth: item.hiddenDescendantDepth,
                        aggregate: false,
                        aggregateMembers: 0
                    )
                case let .smallObjectAggregate(source):
                    return BridgeVisualizationItem(
                        id: catalog.descriptor(id: source.id, parent: source.parent, origin: .hierarchy)?.displayID ?? item.id.rawValue,
                        parent: item.parent?.rawValue,
                        name: ProductMessage(.graph_smaller_items).english,
                        kind: "aggregate",
                        depth: item.depth,
                        branch: item.branchIndex,
                        ancestry: item.ancestry.map { $0 == source.id ? (catalog.descriptor(id: source.id, parent: source.parent, origin: .hierarchy)?.displayID ?? $0.rawValue) : $0.rawValue },
                        bytes: item.weight,
                        incomplete: item.isIncomplete,
                        hiddenDepth: 0,
                        aggregate: true,
                        aggregateMembers: source.memberCount,
                        nameMessage: ProductMessage(.graph_smaller_items)
                    )
                }
            }
            var visualization = chartItems
            let rankedRows = reused?.list ?? page.listEntries.map { entry -> BridgeListItem in
                switch entry {
                case let .item(item):
                    return BridgeListItem(
                        id: item.record.id.rawValue,
                        parent: item.record.parent?.rawValue,
                        name: item.displayName,
                        relativeParentPath: item.relativeParentPath,
                        kind: Self.kindName(item.record.kind),
                        bytes: item.record.aggregateBytes,
                        incomplete: Self.isIncomplete(item.record),
                        aggregate: false,
                        aggregateMembers: 0
                    )
                case let .smallObjectAggregate(item):
                    return BridgeListItem(
                        id: catalog.descriptor(id: item.id, parent: item.parent, origin: .ranked)?.displayID ?? item.id.rawValue,
                        parent: item.parent.rawValue,
                        name: ProductMessage(.graph_smaller_items).english,
                        relativeParentPath: "",
                        kind: "aggregate",
                        bytes: item.bytes,
                        incomplete: item.incomplete || item.arithmeticOverflow,
                        aggregate: true,
                        aggregateMembers: item.memberCount,
                        nameMessage: ProductMessage(.graph_smaller_items)
                    )
                }
            }
            var list = rankedRows
            let aggregatePage = (fileTypeView.enabled ? nil : expansion.context).map {
                BridgeAggregatePage(id: $0.group.displayID, page: expansion.page, pages: expansion.pages,
                                    totalMembers: $0.group.totalCount, state: expansion.state.rawValue)
            }
            if aggregatePage != nil {
                list = expansion.members.map { item in
                    BridgeListItem(id: item.record.id.rawValue, parent: item.record.parent?.rawValue,
                        name: item.displayName, relativeParentPath: item.relativeParentPath,
                        kind: Self.kindName(item.record.kind), bytes: item.record.aggregateBytes,
                        incomplete: Self.isIncomplete(item.record), aggregate: false, aggregateMembers: 0)
                }
            }
            var graphState: BridgeFileTypeGraph?
            let grouping = fileTypeView
            // The type values: the page's held ones while the file-type state
            // keeps their version.
            let types: HeldTypes
            if let held = reused?.types, held.version == grouping.version {
                types = held
            } else {
                var grouped: HeldTypes.Grouped?
                if groupingActive, let graph = typeGraph {
                    let nodesByID = Dictionary(uniqueKeysWithValues: graph.nodes.map { ($0.id, $0) })
                    grouped = (visualization: graph.nodes.map { node in
                        var ancestry = [node.id]
                        var parent = node.parent
                        while let id = parent { ancestry.append(id); parent = nodesByID[id]?.parent }
                        return BridgeVisualizationItem(id: node.id, parent: node.parent,
                            name: node.name, kind: node.member != nil ? "file" : node.depth == 0 ? "directory" : "fileTypeGroup",
                            depth: node.depth, branch: node.branch, ancestry: ancestry.reversed(), bytes: node.bytes,
                            incomplete: node.member?.incomplete ?? grouping.index?.incomplete ?? false, hiddenDepth: 0, aggregate: node.synthetic, aggregateMembers: 0, nameMessage: node.nameMessage,
                            relativeParentPath: node.member?.relativeParentPath)
                    }, members: graph.selectedType.isEmpty ? nil : graph.members.map { member in
                        BridgeListItem(id: member.id.rawValue, parent: member.parent?.rawValue,
                            name: member.name, relativeParentPath: member.relativeParentPath, kind: "file",
                            bytes: member.bytes, incomplete: member.incomplete, aggregate: false, aggregateMembers: 0)
                    }, state: BridgeFileTypeGraph(selectedType: graph.selectedType, page: graph.page, pages: graph.pages, totalMembers: graph.totalMembers))
                }
                types = HeldTypes(version: grouping.version,
                    treemapTypes: BridgeTreemapTypes(grouping, graph: typeGraph, projection: projection, catalog: catalog,
                                                     omitsUnread: omitsUnread),
                    rows: stateValues.20?.rows.map {
                        BridgeFileTypeRow(
                            type: $0.type,
                            percentage: $0.percentage(
                                of: stateValues.20?.totalAllocatedBytes ?? 0
                            ),
                            bytes: $0.allocatedBytes
                        )
                    } ?? [],
                    grouped: grouped)
            }
            if let grouped = types.grouped {
                visualization = grouped.visualization
                if let members = grouped.members { list = members }
                graphState = grouped.state
            }
            let gathered = try await projectGatheredSnapshot(scan: scan, values: gatheredValues,
                                                         visualization: visualization, list: list)
            let elapsed = stateValues.9
            // After the coverage query, one acquisition for this snapshot's
            // remaining values and those `emit` adds, which also keeps a new
            // type graph; nothing awaits or calls back between it and their use.
            let (initialStatistics, validatedPath, cause, workspace) = stateLock.withLock {
                if let graphKey, let typeGraph, heldGraph?.key != graphKey { fileTypeGraph = (graphKey, typeGraph) }
                if reused == nil { projectionCounts.presentations += 1 }
                if reused?.types?.version != types.version { projectionCounts.typeValues += 1 }
                heldPresentation = HeldPresentation(page: page, catalog: catalog, projection: projection,
                    fileTypeScope: fileTypeScope, visualization: chartItems, list: rankedRows, types: types)
                return (initialVolumeStatistics,
                        scanID == scan && validatedInspectionNode == stateValues.12 ? validatedInspectionPath : nil,
                        stateValues.8 ? staleCause : nil,
                        treeWorkspaceLocked(focusedNode: projection.focusedNode.rawValue,
                                            revision: projection.revision.rawValue))
            }
            let capacity = CapacityPresentation.make(initial: initialStatistics,
                reconciliation: page.summary.unaccountedSpace, discoveredBytes: page.summary.root.aggregateBytes,
                state: page.summary.state, metric: stateValues.4,
                wholeVolumeFocus: input.1.rawValue == 0 && stateValues.17 == "ranked",
                rootComplete: page.summary.root.completeness == .complete)
            emit(BridgeSnapshot(
                treemapTypes: types.treemapTypes,
                successfulEmpty: ScanResultPresentation(
                    phase: .init(bridgeState: stateValues.0), hasRevision: projection.revision.rawValue > 0,
                    stale: stateValues.8, rootComplete: page.summary.root.completeness == .complete,
                    issueCount: stateValues.5.issueCount, discoveredNodes: stateValues.5.discoveredNodes,
                    pendingContainers: stateValues.5.pendingContainers,
                    focusedOnRoot: projection.focusedNode.rawValue == 0,
                    hierarchyMemberCount: page.totalListCount).successfulEmpty,
                capacity: capacity,
                aggregatePage: aggregatePage,
                errorMessage: stateValues.2.map { ProductMessage(.scan_failed_detail, messages: ["detail": $0.message]) },
                fileTypeErrorMessage: stateValues.21,
                schema: 1,
                state: stateValues.0,
                stateText: stateValues.1,
                error: stateValues.2?.text,
                rootName: stateValues.3,
                metric: stateValues.4 == .allocatedBytes ? "allocated" : "reported",
                metricLabel: stateValues.4 == .allocatedBytes ? ProductMessage(.metric_allocated).english : ProductMessage(.metric_reported).english,
                revision: projection.revision.rawValue,
                focusedNode: projection.focusedNode.rawValue,
                selectedNode: stateValues.6?.rawValue,
                validatedInspectionNode: stateValues.12?.rawValue,
                validatedInspectionPath: validatedPath,
                fileTypeGraph: graphState,
                ascending: stateValues.7,
                stale: stateValues.8,
                elapsedMilliseconds: elapsed,
                progress: BridgeProgress(
                    nodes: stateValues.5.discoveredNodes,
                    completedContainers: stateValues.5.completedContainers,
                    pendingContainers: stateValues.5.pendingContainers,
                    bytes: stateValues.5.knownBytes,
                    issues: stateValues.5.issueCount,
                    issueCounts: stateValues.5.issueCounts.map {
                        BridgeIssueCount(
                            category: Self.issueCategoryName($0.category),
                            count: $0.count
                        )
                    },
                    recoverableIOCodes: stateValues.22.recoverableIOCodes,
                    phase: stateValues.13,
                    totalNodes: stateValues.14,
                    totalBytes: stateValues.15
                ),
                breadcrumbs: projection.breadcrumbs.map {
                    BridgeBreadcrumb(id: $0.record.id.rawValue, name: $0.displayName)
                },
                visualization: visualization,
                list: list,
                totalListCount: aggregatePage?.totalMembers ?? graphState.map { $0.selectedType.isEmpty ? page.totalListCount : $0.totalMembers } ?? page.totalListCount,
                listMode: stateValues.17,
                fileTypeState: stateValues.18,
                fileTypeError: stateValues.19,
                fileTypeTotalBytes:
                    stateValues.20?.totalAllocatedBytes ?? 0,
                fileTypes: types.rows,
                capabilities: BridgeCapabilities(
                    canCancel: ScanActionEligibility(phase: .init(bridgeState: stateValues.0), hasRoot: true).cancel,
                    canRescan: ScanActionEligibility(phase: .init(bridgeState: stateValues.0), hasRoot: true, gathering: stateValues.23).rescan,
                    canGoBack: stateValues.10,
                    canGoForward: stateValues.11,
                    canGoToParent: stateValues.24
                ),
                performance: stateValues.16
            ), scan: scan, sequence: input.4, gathered: gathered, staleCause: cause, treeWorkspace: workspace)
            // One acquisition takes the member page request and swaps in the
            // file-type task; both tasks start outside it.
            let (aggregateRequest, previousFileTypeTask) = stateLock.withLock {
                () -> (AggregatePageRequest?, Task<Void, Never>?) in
                let aggregate = scanID == scan && focusedNode == input.1 ? aggregateExpansion.takeRequest() : nil
                guard let request = fileTypeRequest, fileTypes.accepts(request) else { return (aggregate, nil) }
                let old = fileTypeTask
                fileTypeTask = Task { [weak self] in await self?.computeFileTypes(request) }
                return (aggregate, old)
            }
            if let request = aggregateRequest {
                Task { [weak self] in
                    guard let self else { return }
                    let context = request.context
                    // A failure leaves the page failed and asks for the refresh
                    // below, which reports a scan the service no longer holds
                    // (its presentation query fails the same way) and asks for
                    // a page the scan has moved past again at the new revision.
                    // The query has no other failure for a request made from
                    // its own revision's groups.
                    let result = try? await service.smallObjectMembers(scan: context.scan,
                        focusedNode: context.focus, parent: context.group.parent,
                        aggregateID: context.group.aggregateID, pageSize: AggregateExpansion.pageSize,
                        pageIndex: request.page, fractionThreshold: context.group.fraction,
                        expectedRevision: context.revision)
                    let committed = stateLock.withLock { aggregateExpansion.complete(request, result: result) }
                    if committed { refresh() }
                }
            }
            previousFileTypeTask?.cancel()

        } catch {
            // A folder rescan may just have removed what this read; its end
            // publishes again.
            guard stateLock.withLock({ refreshScheduler.accepts(ticket) && folderRescan == nil }) else { return }
            setTransientError(error)
        }
    }

    private func emitEmptySnapshot(reportingFailure: Bool = false) {
        let values = stateLock.withLock {
            (
                state, stateText, lastError, rootName, metric, progress,
                focusedNode, selectedNode, sortAscending, stale,
                elapsedTime.milliseconds(at: DispatchTime.now().uptimeNanoseconds), navigation.canGoBack, navigation.canGoForward,
                !rootPath.isEmpty, validatedInspectionNode,
                progressPhase, progressTotalNodes, progressTotalBytes,
                performance, listMode, fileTypeState, fileTypeError,
                fileTypeHistogram, fileTypeMessage, issueDetails, gatheredSession.running,
                // What `emit` adds, read here rather than in an acquisition of its own.
                stale ? staleCause : nil, gatheredSnapshotLocked(),
                treeWorkspaceLocked(focusedNode: focusedNode.rawValue, revision: 0)
            )
        }
        let elapsed = values.10
        emit(BridgeSnapshot(
            errorMessage: values.2.map { ProductMessage(.scan_failed_detail, messages: ["detail": $0.message]) },
            fileTypeErrorMessage: values.23,
            schema: 1,
            state: values.0,
            stateText: values.1,
            error: values.2?.text,
            rootName: values.3,
            metric: values.4 == .allocatedBytes ? "allocated" : "reported",
            metricLabel: values.4 == .allocatedBytes ? ProductMessage(.metric_allocated).english : ProductMessage(.metric_reported).english,
            revision: 0,
            focusedNode: values.6.rawValue,
            selectedNode: values.7?.rawValue,
            validatedInspectionNode: values.14?.rawValue,
            ascending: values.8,
            stale: values.9,
            elapsedMilliseconds: elapsed,
            progress: BridgeProgress(
                nodes: values.5.discoveredNodes,
                completedContainers: values.5.completedContainers,
                pendingContainers: values.5.pendingContainers,
                bytes: values.5.knownBytes,
                issues: values.5.issueCount,
                issueCounts: values.5.issueCounts.map {
                    BridgeIssueCount(
                        category: Self.issueCategoryName($0.category),
                        count: $0.count
                    )
                },
                recoverableIOCodes: values.24.recoverableIOCodes,
                phase: values.15,
                totalNodes: values.16,
                totalBytes: values.17
            ),
            breadcrumbs: [],
            visualization: [],
            list: [],
            totalListCount: 0,
            listMode: values.19,
            fileTypeState: values.20,
            fileTypeError: values.21,
            fileTypeTotalBytes: values.22?.totalAllocatedBytes ?? 0,
            fileTypes: values.22?.rows.map {
                BridgeFileTypeRow(
                    type: $0.type,
                    percentage: $0.percentage(
                        of: values.22?.totalAllocatedBytes ?? 0
                    ),
                    bytes: $0.allocatedBytes
                )
            } ?? [],
            capabilities: BridgeCapabilities(
                canCancel: ScanActionEligibility(phase: .init(bridgeState: values.0), hasRoot: values.13).cancel,
                canRescan: ScanActionEligibility(phase: .init(bridgeState: values.0), hasRoot: values.13, gathering: values.25).rescan,
                canGoBack: values.11,
                canGoForward: values.12,
                canGoToParent: false
            ),
            performance: values.18
        ), gathered: values.27, staleCause: values.26, treeWorkspace: values.28, reportingFailure: reportingFailure)
    }

    private func computeFileTypes(_ request: FileTypeRequest) async {
        let scope = request.scope
        do {
            // The shared policy chooses timing; the adapter executes the sleep.
            try await Task.sleep(for: refreshScheduler.policy.fileTypeDelay)
            let histogram = try await service.fileTypeHistogram(FileTypeQuery(
                scan: scope.scan, root: scope.root, representedNodes: scope.representedNodes))
            let index: FileTypeIndex?
            if scope.requiresIndex { index = try await service.fileTypeIndex(scan: scope.scan, root: scope.root) }
            else { index = nil }
            let accepted = stateLock.withLock {
                fileTypes.complete(request, histogram: histogram, index: index)
            }
            if accepted { await publish() }
        } catch {
            let message = error is CancellationError ? ProductMessage(.file_type_cancelled)
                : ProductMessage(.file_type_failed_detail, messages: ["detail": ProductMessage(error: error)])
            let accepted = stateLock.withLock { fileTypes.fail(request, message: message) }
            if accepted { refresh() }
        }
    }

    private func resetFileTypeState() {
        fileTypeTask?.cancel(); fileTypeTask = nil
        fileTypes.reset()
        fileTypes.setEnabled(productSession.resultsMode == .fileType)
    }

    private func makePerformance(scanElapsed: Duration, stages: ScanStageTimings,
                                 presentationProjection: Duration) -> FrontendPerformance? {
        nativePerformance?(scanElapsed, stages, presentationProjection)
    }

    private func setTransientError(_ error: Error) {
        stateLock.withLock { lastError = (String(describing: error), ProductMessage(error: error)) }
        emitEmptySnapshot()
    }

    /// The members and values of `JSONEncoder().encode(snapshot)` (whose key
    /// order is unspecified either way): unchanged map, list and type-region
    /// arrays reuse their encoded bytes.
    private func encode(_ snapshot: BridgeSnapshot) throws -> Data {
        try encodingLock.withLock {
            if let fault = snapshotEncodingFault?() { throw fault }
            var rest = snapshot
            let visualization = try visualizationFragment.encoded(snapshot.visualization, with: encoder)
            let list = try listFragment.encoded(snapshot.list, with: encoder)
            var regions: Data?
            rest.visualization = []
            rest.list = []
            if var types = rest.treemapTypes, let values = types.regions {
                regions = try typeRegionsFragment.encoded(values, with: encoder)
                types.regions = []
                rest.treemapTypes = types
            }
            // Replacing the whole range keeps the buffer's storage, which
            // removeAll(keepingCapacity:) releases for Data.
            encodedSnapshot.replaceSubrange(encodedSnapshot.startIndex..<encodedSnapshot.endIndex,
                                            with: try encoder.encode(rest))
            guard JSONFragments.splice(&encodedSnapshot, member: Self.visualizationMember, fragment: visualization),
                  JSONFragments.splice(&encodedSnapshot, member: Self.listMember, fragment: list) else {
                return try encoder.encode(snapshot)
            }
            if let regions, !JSONFragments.splice(&encodedSnapshot, member: Self.regionsMember, fragment: regions) {
                return try encoder.encode(snapshot)
            }
            return encodedSnapshot
        }
    }

    /// `staleCause` (nil unless stale), `gathered` and `treeWorkspace` come
    /// from the caller's own state acquisition, with no await or callback
    /// between it and this call. `reportingFailure` marks the error form an
    /// encoding failure publishes.
    private func emit(_ original: BridgeSnapshot, scan: ScanID? = nil, sequence: UInt64? = nil,
                      gathered: BridgeGatheredState, staleCause cause: SnapshotStaleCause?,
                      treeWorkspace: BridgeTreeWorkspace?, reportingFailure: Bool = false) {
        var snapshot = original
        snapshot.failedWithoutResults = ScanResultPresentation.showsFailureRecovery(
            phase: .init(bridgeState: snapshot.state),
            hasVisibleResults: !snapshot.visualization.isEmpty || !snapshot.list.isEmpty)
        let status = ScanStatusPresentation(phase: .init(bridgeState: snapshot.state),
            hasRevision: snapshot.revision > 0, issueCount: snapshot.progress.issues, error: snapshot.error,
            errorDetail: snapshot.errorMessage?.messages?["detail"])
        snapshot.statusMessage = status.title
        snapshot.guidanceMessage = status.guidance
        snapshot.staleCauseMessage = cause?.message
        snapshot.staleStatusMessage = cause?.statusLine
        snapshot.gathered = gathered
        snapshot.treeWorkspace = treeWorkspace
        snapshot.fileTypeErrorMessage = snapshot.fileTypeErrorMessage ?? snapshot.fileTypeError.map { ProductMessage(.file_type_failed_detail, arguments: ["detail": $0]) }
        let data: Data
        do { data = try encode(snapshot) } catch {
            // A programming error: the session's error, published in the
            // error form a failed query takes (no results). If that form fails
            // too, its failure stays the session's error for the next
            // publication, and nothing retries.
            stateLock.withLock { lastError = (String(describing: error), ProductMessage(error: error)) }
            if !reportingFailure { emitEmptySnapshot(reportingFailure: true) }
            return
        }
        callbackLock.withLock {
            if let sequence {
                guard stateLock.withLock({ publicationSequence == sequence && scanID == scan }) else { return }
            }
            guard let callback else { return }
            data.withUnsafeBytes { bytes in
                callback(
                    callbackContext,
                    bytes.bindMemory(to: UInt8.self).baseAddress,
                    bytes.count
                )
            }
        }
    }

    // Caller holds stateLock: the tree workspace, when it shows the snapshot's focus and revision.
    private func treeWorkspaceLocked(focusedNode: UInt32, revision: UInt64) -> BridgeTreeWorkspace? {
        guard treeWorkspaceEnabled, treeWorkspace.context?.root.rawValue == focusedNode,
              treeWorkspace.context?.revision.rawValue == revision else { return nil }
        return BridgeTreeWorkspace(treeWorkspace)
    }

    /// A scan root is a folder, so the URL is built as one and Foundation
    /// looks nothing up; the last component is the same either way.
    static func displayName(for path: String) -> String {
        let value = URL(fileURLWithPath: path, isDirectory: true).lastPathComponent
        return value.isEmpty ? path : value
    }

    private static func kindName(_ kind: NodeKind) -> String {
        switch kind {
        case .directory: "directory"
        case .packageDirectory: "package"
        case .regularFile: "file"
        case .symbolicLink: "link"
        case .other: "other"
        }
    }

    private static func issueCategoryName(_ category: ScanIssueCategory) -> String {
        switch category {
        case .permissionDenied: "permissionDenied"
        case .vanishedOrReplaced: "vanishedOrReplaced"
        case .unsupportedMetadata: "unsupportedMetadata"
        case .mountBoundary: "mountBoundary"
        case .externalSymbolicLink: "externalSymbolicLink"
        case .cycleOrReference: "cycleOrReference"
        case .providerSizeOmitted: "providerSizeOmitted"
        case .materializationRequired: "materializationRequired"
        case .arithmeticOverflow: "arithmeticOverflow"
        case .unexpectedTraversalFailure: "unexpectedTraversalFailure"
        case .recoverableIO: "recoverableIO"
        case .connectionLost: "connectionLost"
        }
    }

    private static func isIncomplete(_ record: NodeRecord) -> Bool {
        if record.lifecycle != .complete { return true }
        if case .incomplete = record.completeness { return true }
        return false
    }
}
