import DiskitLocalization
import Dispatch
import Foundation

package enum TreeStoreNameInterningStrategy: Sendable {
    case separateLookupAndInsertion
    case singleProbe
}

package struct TreeStoreInsertionAttributionSnapshot: Sendable {
    package let insertedNodeCount: UInt64
    package let clockReadCount: UInt64
    package let reusedNameCount: UInt64
    package let newNameCount: UInt64
    package let storedNameGrowthEventCount: UInt64
    package let nameIndexGrowthEventCount: UInt64
    package let validationAndPreparationNanoseconds: UInt64
    package let nameInterningNanoseconds: UInt64
    package let nameKeyConstructionNanoseconds: UInt64
    package let existingNameLookupNanoseconds: UInt64
    package let newNameInsertionNanoseconds: UInt64
    package let storedNameAppendNanoseconds: UInt64
    package let nameIndexInsertionNanoseconds: UInt64
    package let nodeAndInspectionAppendNanoseconds: UInt64
    package let storageOwnershipNanoseconds: UInt64
    package let storageIdentityEntryCount: UInt64
    package let storageNoIdentityEntryCount: UInt64
    package let storageFirstOwnerAssignmentCount: UInt64
    package let storageExistingOwnerCount: UInt64
    package let storageOwnerReassignmentCount: UInt64
    package let storageOwnerRetentionCount: UInt64
    package let storageNoIdentityNanoseconds: UInt64
    package let storageMemberAppendNanoseconds: UInt64
    package let storageOwnerLookupAndFirstAssignmentNanoseconds: UInt64
    package let storageLaterOwnerComparisonAndReassignmentNanoseconds: UInt64
    package let aggregateAndReasonPropagationNanoseconds: UInt64
    package let revisionNanoseconds: UInt64
    package let lifecycleNanoseconds: UInt64
}

package final class TreeStoreInsertionAttribution: @unchecked Sendable {
    private let lock = NSLock()
    private var value = TreeStoreInsertionAttributionSnapshot.zero
    package let nameInterningStrategy: TreeStoreNameInterningStrategy

    package init(
        nameInterningStrategy: TreeStoreNameInterningStrategy =
            .singleProbe
    ) {
        self.nameInterningStrategy = nameInterningStrategy
    }

    fileprivate func record(_ sample: TreeStoreInsertionAttributionSnapshot) {
        lock.lock()
        value = value.adding(sample)
        lock.unlock()
    }

    package func snapshot() -> TreeStoreInsertionAttributionSnapshot {
        lock.lock()
        let snapshot = value
        lock.unlock()
        return snapshot
    }
}

private extension TreeStoreInsertionAttributionSnapshot {
    static let zero = Self(
        insertedNodeCount: 0,
        clockReadCount: 0,
        reusedNameCount: 0,
        newNameCount: 0,
        storedNameGrowthEventCount: 0,
        nameIndexGrowthEventCount: 0,
        validationAndPreparationNanoseconds: 0,
        nameInterningNanoseconds: 0,
        nameKeyConstructionNanoseconds: 0,
        existingNameLookupNanoseconds: 0,
        newNameInsertionNanoseconds: 0,
        storedNameAppendNanoseconds: 0,
        nameIndexInsertionNanoseconds: 0,
        nodeAndInspectionAppendNanoseconds: 0,
        storageOwnershipNanoseconds: 0,
        storageIdentityEntryCount: 0,
        storageNoIdentityEntryCount: 0,
        storageFirstOwnerAssignmentCount: 0,
        storageExistingOwnerCount: 0,
        storageOwnerReassignmentCount: 0,
        storageOwnerRetentionCount: 0,
        storageNoIdentityNanoseconds: 0,
        storageMemberAppendNanoseconds: 0,
        storageOwnerLookupAndFirstAssignmentNanoseconds: 0,
        storageLaterOwnerComparisonAndReassignmentNanoseconds: 0,
        aggregateAndReasonPropagationNanoseconds: 0,
        revisionNanoseconds: 0,
        lifecycleNanoseconds: 0
    )

    func adding(_ other: Self) -> Self {
        Self(
            insertedNodeCount:
                insertedNodeCount &+ other.insertedNodeCount,
            clockReadCount: clockReadCount &+ other.clockReadCount,
            reusedNameCount: reusedNameCount &+ other.reusedNameCount,
            newNameCount: newNameCount &+ other.newNameCount,
            storedNameGrowthEventCount:
                storedNameGrowthEventCount
                &+ other.storedNameGrowthEventCount,
            nameIndexGrowthEventCount:
                nameIndexGrowthEventCount
                &+ other.nameIndexGrowthEventCount,
            validationAndPreparationNanoseconds:
                validationAndPreparationNanoseconds
                &+ other.validationAndPreparationNanoseconds,
            nameInterningNanoseconds:
                nameInterningNanoseconds &+ other.nameInterningNanoseconds,
            nameKeyConstructionNanoseconds:
                nameKeyConstructionNanoseconds
                &+ other.nameKeyConstructionNanoseconds,
            existingNameLookupNanoseconds:
                existingNameLookupNanoseconds
                &+ other.existingNameLookupNanoseconds,
            newNameInsertionNanoseconds:
                newNameInsertionNanoseconds
                &+ other.newNameInsertionNanoseconds,
            storedNameAppendNanoseconds:
                storedNameAppendNanoseconds
                &+ other.storedNameAppendNanoseconds,
            nameIndexInsertionNanoseconds:
                nameIndexInsertionNanoseconds
                &+ other.nameIndexInsertionNanoseconds,
            nodeAndInspectionAppendNanoseconds:
                nodeAndInspectionAppendNanoseconds
                &+ other.nodeAndInspectionAppendNanoseconds,
            storageOwnershipNanoseconds:
                storageOwnershipNanoseconds
                &+ other.storageOwnershipNanoseconds,
            storageIdentityEntryCount:
                storageIdentityEntryCount
                &+ other.storageIdentityEntryCount,
            storageNoIdentityEntryCount:
                storageNoIdentityEntryCount
                &+ other.storageNoIdentityEntryCount,
            storageFirstOwnerAssignmentCount:
                storageFirstOwnerAssignmentCount
                &+ other.storageFirstOwnerAssignmentCount,
            storageExistingOwnerCount:
                storageExistingOwnerCount
                &+ other.storageExistingOwnerCount,
            storageOwnerReassignmentCount:
                storageOwnerReassignmentCount
                &+ other.storageOwnerReassignmentCount,
            storageOwnerRetentionCount:
                storageOwnerRetentionCount
                &+ other.storageOwnerRetentionCount,
            storageNoIdentityNanoseconds:
                storageNoIdentityNanoseconds
                &+ other.storageNoIdentityNanoseconds,
            storageMemberAppendNanoseconds:
                storageMemberAppendNanoseconds
                &+ other.storageMemberAppendNanoseconds,
            storageOwnerLookupAndFirstAssignmentNanoseconds:
                storageOwnerLookupAndFirstAssignmentNanoseconds
                &+ other.storageOwnerLookupAndFirstAssignmentNanoseconds,
            storageLaterOwnerComparisonAndReassignmentNanoseconds:
                storageLaterOwnerComparisonAndReassignmentNanoseconds
                &+ other.storageLaterOwnerComparisonAndReassignmentNanoseconds,
            aggregateAndReasonPropagationNanoseconds:
                aggregateAndReasonPropagationNanoseconds
                &+ other.aggregateAndReasonPropagationNanoseconds,
            revisionNanoseconds:
                revisionNanoseconds &+ other.revisionNanoseconds,
            lifecycleNanoseconds:
                lifecycleNanoseconds &+ other.lifecycleNanoseconds
        )
    }
}

public actor TreeStore {
    enum ImportResult: Sendable {
        case completed(insertedNodes: Int)
        case cancelled
    }

    struct InitialChild: Sendable {
        enum Lifecycle: Sendable {
            case enumerating
            case complete(IncompletenessReasons)
        }

        let entry: DiscoveredEntry
        let lifecycle: Lifecycle
    }

    /// Includes the focused real node and synthetic aggregate items. The bound
    /// is independent of tree width and applies before data crosses the actor.
    public nonisolated static let presentationItemLimit = 10_000

    private struct AttributedNameInterningSample {
        let reusedNameCount: UInt64
        let newNameCount: UInt64
        let storedNameGrowthEventCount: UInt64
        let nameIndexGrowthEventCount: UInt64
        let clockReadCount: UInt64
        let keyConstructionNanoseconds: UInt64
        let lookupNanoseconds: UInt64
        let storedNameAppendNanoseconds: UInt64
        let nameIndexInsertionNanoseconds: UInt64
        let endedAt: UInt64
    }

    private struct AttributedStorageOwnershipSample {
        let identityEntryCount: UInt64
        let noIdentityEntryCount: UInt64
        let firstOwnerAssignmentCount: UInt64
        let existingOwnerCount: UInt64
        let ownerReassignmentCount: UInt64
        let ownerRetentionCount: UInt64
        let clockReadCount: UInt64
        let noIdentityNanoseconds: UInt64
        let ownerLookupAndFirstAssignmentNanoseconds: UInt64
        let laterOwnerComparisonAndReassignmentNanoseconds: UInt64
        let endedAt: UInt64

        var totalNanoseconds: UInt64 {
            noIdentityNanoseconds
                &+ ownerLookupAndFirstAssignmentNanoseconds
                &+ laterOwnerComparisonAndReassignmentNanoseconds
        }
    }

    fileprivate struct StoredNode: Sendable {
        var parent: NodeID?
        var firstChild: NodeID?
        var nextSibling: NodeID?
        var name: NameID
        var kind: NodeKind
        var reportedBytes: UInt64?
        var contributedBytes: UInt64
        var aggregateBytes: UInt64
        var lifecycle: NodeLifecycle
        var flags: NodeFlags
        /// The node's own problems and those of everything beneath it.
        var reasons: IncompletenessReasons
        /// Its own alone, in what was padding: a folder rescan works out
        /// `reasons` again from these.
        var ownReasons: IncompletenessReasons
        var storageIdentity: StorageIdentity?
    }

    /// Bytes appended under one parent and not yet added to it and its
    /// ancestors, so that a batch walks the ancestors once. The sum
    /// saturates; once it overflows, adding it marks every ancestor
    /// overflowed, as adding the entries one at a time would.
    private struct PendingAddition {
        let parent: NodeID
        var amount: UInt64 = 0
        var overflowed = false

        mutating func add(_ bytes: UInt64) {
            let (sum, overflow) = amount.addingReportingOverflow(bytes)
            amount = overflow ? .max : sum
            overflowed = overflowed || overflow
        }
    }

    public nonisolated let scanID: ScanID
    public nonisolated let rootID = NodeID(rawValue: 0)

    private var revisionValue = Revision(rawValue: 1)
    private var stateValue: CoreScanState = .active
    private var nodes: [StoredNode]
    /// Names packed into one arena, found by their bytes.
    private var names: NameArena
    private var nameIndex: NameIndex
    private var storageOwners: [StorageIdentity: NodeID] = [:]
    /// Owner-map writes so far, an import's staged ones included. Tests bound
    /// ownership maintenance by this operation count, not by elapsed time.
    private(set) var storageOwnerWriteCount = 0
    /// Presentation pages projected, not reused; tests read it.
    private(set) var presentationProjectionCount = 0
    /// List candidates compared, ranking pages' lists and ordering their
    /// rows, and list rows' parent paths made. Tests bound a page's work by
    /// these operation counts, not by elapsed time.
    private(set) var presentationComparisonCount = 0
    private(set) var parentPathCount = 0
    /// List rows written as the list's ranking keeps them in order, and the
    /// bytes they make; tests bound the rows' moves by them.
    var presentationRowMoveCount: Int { listRanking.movedRows }
    var presentationRowBytesMoved: Int { listRanking.movedBytes }
    /// Allocations, fresh or grown, of the presentation page's queue and
    /// visited node's children, and of the parent-path table a presentation
    /// or member page's rows share; tests bound a page's by them.
    private(set) var presentationQueueAllocationCount = 0
    private(set) var projectedChildrenAllocationCount = 0
    private(set) var parentPathTableAllocationCount = 0
    /// Allocations, fresh or grown, of the presentation page's breadcrumb
    /// ancestors and the member page's held members, and of the arrays a
    /// presentation page hands to the caller sized before they are filled:
    /// its breadcrumbs, hierarchy items and list items.
    private(set) var breadcrumbAncestorsAllocationCount = 0
    private(set) var heldMembersAllocationCount = 0
    private(set) var breadcrumbsAllocationCount = 0
    private(set) var hierarchyItemsAllocationCount = 0
    private(set) var listItemsAllocationCount = 0
    /// Siblings compared for tree pages, ranking them and ordering a page's
    /// rows, and Smaller Objects members compared sorting an aggregate's
    /// members for its pages. Tests bound the pages' work by these operation
    /// counts.
    private(set) var treeComparisonCount = 0
    private(set) var memberComparisonCount = 0
    private var inspectionIdentities: [AdapterInspectionIdentity?]
    private var unaccountedSpaceValue: UnaccountedSpaceRecord?
    /// What a folder rescan needs besides the nodes: the issues of
    /// each entry that has any, the folder each followed link leads to, and
    /// how many slots hold no entry any more.
    private var issues: [NodeID: [EntryIssue]] = [:]
    private var followedTargets: [NodeID: StorageIdentity] = [:]
    private var removedCount = 0
    /// Child-name indexes built on demand for size-relevant staleness, only
    /// once the arena no longer changes.
    /// Keyed by views of the name arena's comparison bytes.
    private var changeLookupIndexes: [NodeID: [ArraySlice<UInt8>: NodeID]] = [:]
    private var changeLookupIndexedEntries = 0
    private var changeLookupIndexLimit = 1_000_000
    /// A list item's parent names, from the item up, held for every item.
    private var parentNames: [String] = []
    /// The last member page's aggregate members, sorted, with the revision,
    /// focus, parent and fraction they were sorted for; another
    /// aggregate's or revision's members refill them.
    /// simplified: one aggregate's members stay held until a member page of
    /// another aggregate or revision replaces them, and the buffer keeps the
    /// widest aggregate's capacity, at 4 bytes a member; drop them when the
    /// revision advances if a held list's memory comes to matter.
    private var heldMembersKey: (Revision, NodeID, NodeID, Double)?
    private var heldMembers: [NodeID] = []
    /// A tree page's and a presentation list's rows as they are ranked,
    /// held and reused from page to page. The list ranks node
    /// IDs, Smaller Objects as its first member's.
    private var treeRanking = PageRanking<NodeID>()
    private var listRanking = PageRanking<NodeID>()
    /// The siblings after the last tree page's end, as its ranking turned
    /// them away, with the cursor it handed out and the parent's sibling
    /// count: the page after it, at the same revision, ranks only them.
    /// simplified: one parent's siblings after its last page stay held, up
    /// to the parent's width at 4 bytes each, and the buffer keeps the
    /// widest such parent's capacity; another parent's page replaces them,
    /// so two parents walked in turn compare each sibling with the cursor
    /// again. Hold one per parent if that comes to matter.
    private var treeRest: [NodeID] = []
    private var treeRestCursor: (cursor: TreePageCursor, totalCount: Int)?
    /// The presentation page's queue of nodes to visit and one visited
    /// node's children, and the parent paths a presentation or member
    /// page's rows share, each refilled from page to page; the
    /// focus and its ancestors, for the breadcrumbs, refilled too.
    /// The queue holds each node's depth and, once it is
    /// visited, whether its item hides descendants, so the items are made
    /// from it at their final count.
    /// simplified: each keeps the widest page's capacity so far, the queue
    /// and the children up to the hierarchy's item limit at 16 and 4 bytes
    /// an entry, the table up to a list page's parents, the ancestors up to
    /// the deepest focus at 4 bytes, and the last page's paths stay until
    /// the next page clears them. Shrink them after a wide page if that
    /// memory comes to matter.
    private var presentationQueue: [(id: NodeID, hasHiddenDescendants: Bool, depth: Int)] = []
    private var projectedChildren: [NodeID] = []
    private var parentPaths: [NodeID: (depth: Int, relativeParentPath: String)] = [:]
    private var breadcrumbAncestors: [NodeID] = []

    public init(scanID: ScanID, root: DiscoveredEntry) {
        self.scanID = scanID
        let name = NameID(rawValue: 0)
        var rootNames = NameArena()
        var rootNameIndex = NameIndex()
        root.name.withBytes { display, comparison in
            let hash = NameIndex.hash(comparison)
            rootNameIndex.reserveOneMore(in: rootNames)
            let slot = rootNameIndex.probe(
                hash: hash,
                display: display,
                comparison: comparison,
                in: rootNames
            ).slot
            let id = rootNames.append(display: display, comparison: comparison)
            rootNameIndex.insert(id, hash: hash, at: slot)
        }
        names = rootNames
        nameIndex = rootNameIndex
        var flags = root.flags
        var reasons: IncompletenessReasons = []
        if root.reportedBytes == nil {
            flags.insert(.metadataUnavailable)
            reasons.insert(.unknownBytes)
        }
        nodes = [StoredNode(
            parent: nil,
            firstChild: nil,
            nextSibling: nil,
            name: name,
            kind: root.kind,
            reportedBytes: root.reportedBytes,
            contributedBytes: root.reportedBytes ?? 0,
            aggregateBytes: root.reportedBytes ?? 0,
            lifecycle: .discovered,
            flags: flags,
            reasons: reasons,
            ownReasons: reasons,
            storageIdentity: root.storageIdentity
        )]
        inspectionIdentities = [root.inspectionIdentity]
        if let identity = root.storageIdentity {
            storageOwners[identity] = NodeID(rawValue: 0)
            nodes[0].flags.insert(.storageOwner)
        }
    }

    public var revision: Revision { revisionValue }
    public var state: CoreScanState { stateValue }
    public var count: Int { nodes.count - removedCount }

    /// Arena-only metrics. Shared names and identity indexes are intentionally
    /// separate so the core node-layout budget can be tracked independently.
    public var storageMetrics: CoreStorageMetrics {
        CoreStorageMetrics(
            nodeCount: nodes.count,
            nodeStride: MemoryLayout<StoredNode>.stride,
            arenaCapacityBytes: nodes.capacity * MemoryLayout<StoredNode>.stride
        )
    }

    @discardableResult
    public func insert(_ entry: DiscoveredEntry, under parent: NodeID) throws -> NodeID {
        var pending = PendingAddition(parent: parent)
        let id = try appendChild(entry, under: parent, pending: &pending)
        addPending(&pending)
        advanceRevision()
        return id
    }

    /// Appends one entry under `parent` and settles its storage ownership.
    /// Its bytes are left in `pending`, for the caller to add to the ancestors
    /// once per batch, and the caller advances the revision.
    private func appendChild(
        _ entry: DiscoveredEntry,
        under parent: NodeID,
        pending: inout PendingAddition
    ) throws -> NodeID {
        guard case .active = stateValue else { throw TreeStoreError.scanIsCancelling }
        let parentIndex = try index(for: parent)
        guard isTraversalContainer(nodes[parentIndex]) else {
            throw TreeStoreError.parentIsNotContainer(parent)
        }
        guard nodes.count <= Int(UInt32.max) else { throw TreeStoreError.capacityExceeded }

        let id = NodeID(rawValue: UInt32(nodes.count))
        let name = try intern(entry.name)
        var flags = entry.flags
        var reasons: IncompletenessReasons = []
        if entry.reportedBytes == nil {
            flags.insert(.metadataUnavailable)
            reasons.insert(.unknownBytes)
        }

        let previousFirstChild = nodes[parentIndex].firstChild
        nodes[parentIndex].firstChild = id
        nodes.append(StoredNode(
            parent: parent,
            firstChild: nil,
            nextSibling: previousFirstChild,
            name: name,
            kind: entry.kind,
            reportedBytes: entry.reportedBytes,
            contributedBytes: entry.reportedBytes ?? 0,
            aggregateBytes: entry.reportedBytes ?? 0,
            lifecycle: .discovered,
            flags: flags,
            reasons: reasons,
            ownReasons: reasons,
            storageIdentity: entry.storageIdentity
        ))
        inspectionIdentities.append(entry.inspectionIdentity)

        if let identity = entry.storageIdentity {
            assignStorageOwnership(identity, toCandidate: id, pending: &pending)
        }
        pending.add(nodes[Int(id.rawValue)].contributedBytes)
        if !reasons.isEmpty {
            propagateReasons(from: parent, reasons: reasons.union(.unknownDescendants))
        }
        return id
    }

    /// Inserts one completed directory enumeration without crossing the actor
    /// boundary separately for every insert and initial lifecycle transition.
    /// Accounting ends as it does through the scalar operations, but the
    /// batch's bytes reach the ancestors in one walk and the revision advances
    /// once for the batch: one actor call inserts it, so no reader, snapshot
    /// or change notice can see it part-inserted.
    ///
    /// Returns the raw ids of the children inserted, in order: each insert
    /// appends one node, so they are contiguous. Cancellation can
    /// end the batch early.
    ///
    /// `measuredBytes`, the parent's own bytes measured as it was listed,
    /// replace those it was inserted with first, in the same revision.
    func insertInitialChildren(
        _ children: [InitialChild],
        under parent: NodeID,
        measuredBytes: UInt64? = nil,
        attribution: TreeStoreInsertionAttribution? = nil
    ) throws -> Range<Int> {
        let measured = try measuredBytes.map { try setMeasuredBytes($0, of: parent) } ?? false
        var pending = PendingAddition(parent: parent)
        let firstNewNode = nodes.count
        guard let attribution else {
            // Also when an insert throws or cancellation ends the batch early.
            defer {
                addPending(&pending)
                if measured || nodes.count > firstNewNode { advanceRevision() }
            }
            for child in children {
                if Task.isCancelled { break }
                let id = try appendChild(child.entry, under: parent, pending: &pending)
                switch child.lifecycle {
                case .enumerating:
                    try markEnumerating(id)
                case let .complete(reasons):
                    try markComplete(id, reasons: reasons)
                }
            }
            return firstNewNode ..< nodes.count
        }
        guard !children.isEmpty else {
            if measured { advanceRevision() }
            return firstNewNode ..< firstNewNode
        }

        var sample = TreeStoreInsertionAttributionSnapshot.zero
        defer {
            let propagationStartedAt = DispatchTime.now().uptimeNanoseconds
            addPending(&pending)
            let revisionStartedAt = DispatchTime.now().uptimeNanoseconds
            if measured || nodes.count > firstNewNode { advanceRevision() }
            let endedAt = DispatchTime.now().uptimeNanoseconds
            attribution.record(sample.adding(
                TreeStoreInsertionAttributionSnapshot(
                    insertedNodeCount: 0,
                    clockReadCount: 3,
                    reusedNameCount: 0,
                    newNameCount: 0,
                    storedNameGrowthEventCount: 0,
                    nameIndexGrowthEventCount: 0,
                    validationAndPreparationNanoseconds: 0,
                    nameInterningNanoseconds: 0,
                    nameKeyConstructionNanoseconds: 0,
                    existingNameLookupNanoseconds: 0,
                    newNameInsertionNanoseconds: 0,
                    storedNameAppendNanoseconds: 0,
                    nameIndexInsertionNanoseconds: 0,
                    nodeAndInspectionAppendNanoseconds: 0,
                    storageOwnershipNanoseconds: 0,
                    storageIdentityEntryCount: 0,
                    storageNoIdentityEntryCount: 0,
                    storageFirstOwnerAssignmentCount: 0,
                    storageExistingOwnerCount: 0,
                    storageOwnerReassignmentCount: 0,
                    storageOwnerRetentionCount: 0,
                    storageNoIdentityNanoseconds: 0,
                    storageMemberAppendNanoseconds: 0,
                    storageOwnerLookupAndFirstAssignmentNanoseconds: 0,
                    storageLaterOwnerComparisonAndReassignmentNanoseconds: 0,
                    aggregateAndReasonPropagationNanoseconds:
                        revisionStartedAt - propagationStartedAt,
                    revisionNanoseconds: endedAt - revisionStartedAt,
                    lifecycleNanoseconds: 0
                )
            ))
        }
        for child in children {
            if Task.isCancelled { break }
            let (id, insertionSample) = try attributedInsert(
                child.entry,
                under: parent,
                nameInterningStrategy: attribution.nameInterningStrategy,
                pending: &pending
            )
            let lifecycleStartedAt = DispatchTime.now().uptimeNanoseconds
            switch child.lifecycle {
            case .enumerating:
                try markEnumerating(id)
            case let .complete(reasons):
                try markComplete(id, reasons: reasons)
            }
            let lifecycleEndedAt = DispatchTime.now().uptimeNanoseconds
            sample = sample.adding(insertionSample).adding(
                TreeStoreInsertionAttributionSnapshot(
                    insertedNodeCount: 0,
                    clockReadCount: 2,
                    reusedNameCount: 0,
                    newNameCount: 0,
                    storedNameGrowthEventCount: 0,
                    nameIndexGrowthEventCount: 0,
                    validationAndPreparationNanoseconds: 0,
                    nameInterningNanoseconds: 0,
                    nameKeyConstructionNanoseconds: 0,
                    existingNameLookupNanoseconds: 0,
                    newNameInsertionNanoseconds: 0,
                    storedNameAppendNanoseconds: 0,
                    nameIndexInsertionNanoseconds: 0,
                    nodeAndInspectionAppendNanoseconds: 0,
                    storageOwnershipNanoseconds: 0,
                    storageIdentityEntryCount: 0,
                    storageNoIdentityEntryCount: 0,
                    storageFirstOwnerAssignmentCount: 0,
                    storageExistingOwnerCount: 0,
                    storageOwnerReassignmentCount: 0,
                    storageOwnerRetentionCount: 0,
                    storageNoIdentityNanoseconds: 0,
                    storageMemberAppendNanoseconds: 0,
                    storageOwnerLookupAndFirstAssignmentNanoseconds: 0,
                    storageLaterOwnerComparisonAndReassignmentNanoseconds: 0,
                    aggregateAndReasonPropagationNanoseconds: 0,
                    revisionNanoseconds: 0,
                    lifecycleNanoseconds:
                        lifecycleEndedAt - lifecycleStartedAt
                )
            )
        }
        return firstNewNode ..< nodes.count
    }

    private func attributedInsert(
        _ entry: DiscoveredEntry,
        under parent: NodeID,
        nameInterningStrategy: TreeStoreNameInterningStrategy,
        pending: inout PendingAddition
    ) throws -> (NodeID, TreeStoreInsertionAttributionSnapshot) {
        var startedAt = DispatchTime.now().uptimeNanoseconds
        guard case .active = stateValue else {
            throw TreeStoreError.scanIsCancelling
        }
        let parentIndex = try index(for: parent)
        guard isTraversalContainer(nodes[parentIndex]) else {
            throw TreeStoreError.parentIsNotContainer(parent)
        }
        guard nodes.count <= Int(UInt32.max) else {
            throw TreeStoreError.capacityExceeded
        }

        let id = NodeID(rawValue: UInt32(nodes.count))
        var flags = entry.flags
        var reasons: IncompletenessReasons = []
        if entry.reportedBytes == nil {
            flags.insert(.metadataUnavailable)
            reasons.insert(.unknownBytes)
        }
        var now = DispatchTime.now().uptimeNanoseconds
        let validationAndPreparationNanoseconds = now - startedAt

        let (name, nameSample) = try attributedIntern(
            entry.name,
            startedAt: now,
            strategy: nameInterningStrategy
        )
        now = nameSample.endedAt
        let nameInterningNanoseconds =
            nameSample.keyConstructionNanoseconds
            &+ nameSample.lookupNanoseconds
            &+ nameSample.storedNameAppendNanoseconds
            &+ nameSample.nameIndexInsertionNanoseconds

        startedAt = now
        let previousFirstChild = nodes[parentIndex].firstChild
        nodes[parentIndex].firstChild = id
        nodes.append(StoredNode(
            parent: parent,
            firstChild: nil,
            nextSibling: previousFirstChild,
            name: name,
            kind: entry.kind,
            reportedBytes: entry.reportedBytes,
            contributedBytes: entry.reportedBytes ?? 0,
            aggregateBytes: entry.reportedBytes ?? 0,
            lifecycle: .discovered,
            flags: flags,
            reasons: reasons,
            ownReasons: reasons,
            storageIdentity: entry.storageIdentity
        ))
        inspectionIdentities.append(entry.inspectionIdentity)
        now = DispatchTime.now().uptimeNanoseconds
        let nodeAndInspectionAppendNanoseconds = now - startedAt

        let storageSample = attributedAssignStorageOwnership(
            entry.storageIdentity,
            toCandidate: id,
            startedAt: now,
            pending: &pending
        )
        now = storageSample.endedAt
        let storageOwnershipNanoseconds = storageSample.totalNanoseconds

        // The batch adds its bytes to the ancestors and advances the revision
        // once, timed by the caller.
        startedAt = now
        pending.add(nodes[Int(id.rawValue)].contributedBytes)
        if !reasons.isEmpty {
            propagateReasons(
                from: parent,
                reasons: reasons.union(.unknownDescendants)
            )
        }
        now = DispatchTime.now().uptimeNanoseconds
        let aggregateAndReasonPropagationNanoseconds = now - startedAt

        return (
            id,
            TreeStoreInsertionAttributionSnapshot(
                insertedNodeCount: 1,
                clockReadCount:
                    4
                    &+ nameSample.clockReadCount
                    &+ storageSample.clockReadCount,
                reusedNameCount: nameSample.reusedNameCount,
                newNameCount: nameSample.newNameCount,
                storedNameGrowthEventCount:
                    nameSample.storedNameGrowthEventCount,
                nameIndexGrowthEventCount:
                    nameSample.nameIndexGrowthEventCount,
                validationAndPreparationNanoseconds:
                    validationAndPreparationNanoseconds,
                nameInterningNanoseconds: nameInterningNanoseconds,
                nameKeyConstructionNanoseconds:
                    nameSample.keyConstructionNanoseconds,
                existingNameLookupNanoseconds:
                    nameSample.lookupNanoseconds,
                newNameInsertionNanoseconds:
                    nameSample.storedNameAppendNanoseconds
                    &+ nameSample.nameIndexInsertionNanoseconds,
                storedNameAppendNanoseconds:
                    nameSample.storedNameAppendNanoseconds,
                nameIndexInsertionNanoseconds:
                    nameSample.nameIndexInsertionNanoseconds,
                nodeAndInspectionAppendNanoseconds:
                    nodeAndInspectionAppendNanoseconds,
                storageOwnershipNanoseconds: storageOwnershipNanoseconds,
                storageIdentityEntryCount:
                    storageSample.identityEntryCount,
                storageNoIdentityEntryCount:
                    storageSample.noIdentityEntryCount,
                storageFirstOwnerAssignmentCount:
                    storageSample.firstOwnerAssignmentCount,
                storageExistingOwnerCount:
                    storageSample.existingOwnerCount,
                storageOwnerReassignmentCount:
                    storageSample.ownerReassignmentCount,
                storageOwnerRetentionCount:
                    storageSample.ownerRetentionCount,
                storageNoIdentityNanoseconds:
                    storageSample.noIdentityNanoseconds,
                storageMemberAppendNanoseconds: 0,
                storageOwnerLookupAndFirstAssignmentNanoseconds:
                    storageSample.ownerLookupAndFirstAssignmentNanoseconds,
                storageLaterOwnerComparisonAndReassignmentNanoseconds:
                    storageSample
                        .laterOwnerComparisonAndReassignmentNanoseconds,
                aggregateAndReasonPropagationNanoseconds:
                    aggregateAndReasonPropagationNanoseconds,
                revisionNanoseconds: 0,
                lifecycleNanoseconds: 0
            )
        )
    }

    private func attributedIntern(
        _ name: DiscoveredName,
        startedAt: UInt64,
        strategy: TreeStoreNameInterningStrategy
    ) throws -> (NameID, AttributedNameInterningSample) {
        switch strategy {
        case .separateLookupAndInsertion:
            return try attributedInternWithSeparateProbes(
                name,
                startedAt: startedAt
            )
        case .singleProbe:
            return try attributedInternWithSingleProbe(
                name,
                startedAt: startedAt
            )
        }
    }

    /// A lookup probe, then for a new name an append and a second probe for
    /// its slot. Hashing the bytes in place stands where the key was built.
    private func attributedInternWithSeparateProbes(
        _ name: DiscoveredName,
        startedAt: UInt64
    ) throws -> (NameID, AttributedNameInterningSample) {
        try name.withBytes { display, comparison in
            let hash = NameIndex.hash(comparison)
            let keyEndedAt = DispatchTime.now().uptimeNanoseconds
            if let existing = nameIndex.probe(
                hash: hash,
                display: display,
                comparison: comparison,
                in: names
            ).found {
                let lookupEndedAt = DispatchTime.now().uptimeNanoseconds
                return (
                    existing,
                    AttributedNameInterningSample(
                        reusedNameCount: 1,
                        newNameCount: 0,
                        storedNameGrowthEventCount: 0,
                        nameIndexGrowthEventCount: 0,
                        clockReadCount: 2,
                        keyConstructionNanoseconds: keyEndedAt - startedAt,
                        lookupNanoseconds: lookupEndedAt - keyEndedAt,
                        storedNameAppendNanoseconds: 0,
                        nameIndexInsertionNanoseconds: 0,
                        endedAt: lookupEndedAt
                    )
                )
            }
            let lookupEndedAt = DispatchTime.now().uptimeNanoseconds
            guard names.count <= Int(UInt32.max) else {
                throw TreeStoreError.capacityExceeded
            }
            let storedNameCapacity = names.capacity
            let id = names.append(display: display, comparison: comparison)
            let appendEndedAt = DispatchTime.now().uptimeNanoseconds
            let storedNameGrowthEventCount: UInt64 =
                names.capacity == storedNameCapacity ? 0 : 1
            let nameIndexCapacity = nameIndex.capacity
            // The new name is not indexed yet, so the probe ends at an empty
            // slot.
            nameIndex.reserveOneMore(in: names)
            let slot = nameIndex.probe(
                hash: hash,
                display: display,
                comparison: comparison,
                in: names
            ).slot
            nameIndex.insert(id, hash: hash, at: slot)
            let insertionEndedAt = DispatchTime.now().uptimeNanoseconds
            return (
                id,
                AttributedNameInterningSample(
                    reusedNameCount: 0,
                    newNameCount: 1,
                    storedNameGrowthEventCount: storedNameGrowthEventCount,
                    nameIndexGrowthEventCount:
                        nameIndex.capacity == nameIndexCapacity ? 0 : 1,
                    clockReadCount: 4,
                    keyConstructionNanoseconds: keyEndedAt - startedAt,
                    lookupNanoseconds: lookupEndedAt - keyEndedAt,
                    storedNameAppendNanoseconds:
                        appendEndedAt - lookupEndedAt,
                    nameIndexInsertionNanoseconds:
                        insertionEndedAt - appendEndedAt,
                    endedAt: insertionEndedAt
                )
            )
        }
    }

    /// One probe finds the name or takes its slot, then a new name is
    /// appended. Hashing the bytes in place stands where the key was built.
    private func attributedInternWithSingleProbe(
        _ name: DiscoveredName,
        startedAt: UInt64
    ) throws -> (NameID, AttributedNameInterningSample) {
        try name.withBytes { display, comparison in
            let hash = NameIndex.hash(comparison)
            let keyEndedAt = DispatchTime.now().uptimeNanoseconds

            // Once every UInt32 identifier has been consumed, preserve the
            // established behavior: existing names remain reusable while a
            // miss reports capacity exhaustion.
            guard names.count <= Int(UInt32.max) else {
                if let existing = nameIndex.probe(
                    hash: hash,
                    display: display,
                    comparison: comparison,
                    in: names
                ).found {
                    let lookupEndedAt = DispatchTime.now().uptimeNanoseconds
                    return (
                        existing,
                        AttributedNameInterningSample(
                            reusedNameCount: 1,
                            newNameCount: 0,
                            storedNameGrowthEventCount: 0,
                            nameIndexGrowthEventCount: 0,
                            clockReadCount: 2,
                            keyConstructionNanoseconds: keyEndedAt - startedAt,
                            lookupNanoseconds: lookupEndedAt - keyEndedAt,
                            storedNameAppendNanoseconds: 0,
                            nameIndexInsertionNanoseconds: 0,
                            endedAt: lookupEndedAt
                        )
                    )
                }
                throw TreeStoreError.capacityExceeded
            }

            let nameIndexCapacity = nameIndex.capacity
            nameIndex.reserveOneMore(in: names)
            let probe = nameIndex.probe(
                hash: hash,
                display: display,
                comparison: comparison,
                in: names
            )
            if let existing = probe.found {
                let probeEndedAt = DispatchTime.now().uptimeNanoseconds
                return (
                    existing,
                    AttributedNameInterningSample(
                        reusedNameCount: 1,
                        newNameCount: 0,
                        storedNameGrowthEventCount: 0,
                        nameIndexGrowthEventCount: 0,
                        clockReadCount: 2,
                        keyConstructionNanoseconds: keyEndedAt - startedAt,
                        lookupNanoseconds: probeEndedAt - keyEndedAt,
                        storedNameAppendNanoseconds: 0,
                        nameIndexInsertionNanoseconds: 0,
                        endedAt: probeEndedAt
                    )
                )
            }
            // The slot is taken before the append, as the defaulted
            // dictionary subscript inserted the key first.
            let id = NameID(rawValue: UInt32(names.count))
            nameIndex.insert(id, hash: hash, at: probe.slot)
            let probeEndedAt = DispatchTime.now().uptimeNanoseconds

            let storedNameCapacity = names.capacity
            let appendStartedAt = DispatchTime.now().uptimeNanoseconds
            _ = names.append(display: display, comparison: comparison)
            let appendEndedAt = DispatchTime.now().uptimeNanoseconds
            return (
                id,
                AttributedNameInterningSample(
                    reusedNameCount: 0,
                    newNameCount: 1,
                    storedNameGrowthEventCount:
                        names.capacity == storedNameCapacity ? 0 : 1,
                    nameIndexGrowthEventCount:
                        nameIndex.capacity == nameIndexCapacity ? 0 : 1,
                    clockReadCount: 4,
                    keyConstructionNanoseconds: keyEndedAt - startedAt,
                    lookupNanoseconds: 0,
                    storedNameAppendNanoseconds:
                        appendEndedAt - appendStartedAt,
                    nameIndexInsertionNanoseconds:
                        probeEndedAt - keyEndedAt,
                    endedAt: appendEndedAt
                )
            )
        }
    }

    /// Atomically replaces the root-only discovery arena with a completed
    /// scanner-owned tree. Adapters supply portable entries and parent
    /// indices; storage ownership, aggregate accounting, lifecycle state, and
    /// retained-query storage remain scanner responsibilities.
    func importCompleteTree(
        _ importValue: ScannerTreeImport,
        attribution: TreeStoreInsertionAttribution? = nil
    ) throws -> ImportResult {
        // Developer attribution only: stage clocks, plus one clock pair per
        // node around name interning.
        let timed = attribution != nil
        func clock() -> UInt64 { timed ? DispatchTime.now().uptimeNanoseconds : 0 }
        var clockReads: UInt64 = 0
        var stageStartedAt = clock()
        var preparationNanoseconds: UInt64 = 0
        var interningNanoseconds: UInt64 = 0
        var appendNanoseconds: UInt64 = 0
        var ownershipNanoseconds: UInt64 = 0
        var aggregationNanoseconds: UInt64 = 0
        var identityEntries: UInt64 = 0
        var reassignments: UInt64 = 0
        func endStage(_ total: inout UInt64) {
            guard timed else { return }
            let now = clock()
            total &+= now &- stageStartedAt
            stageStartedAt = now
            clockReads &+= 1
        }
        guard case .active = stateValue else {
            throw TreeStoreError.scanIsCancelling
        }
        guard nodes.count == 1, nodes[0].lifecycle == .enumerating else {
            throw TreeStoreError.invalidLifecycleTransition(rootID)
        }
        guard importValue.nodes.count <= Int(UInt32.max) else {
            throw TreeStoreError.capacityExceeded
        }
        if Task.isCancelled { return .cancelled }

        var importedNodes = nodes
        var importedNames = names
        var importedNameIndex = nameIndex
        var importedStorageOwners = storageOwners
        var importedInspectionIdentities = inspectionIdentities
        importedNodes.reserveCapacity(importValue.nodes.count + 1)
        importedInspectionIdentities.reserveCapacity(importValue.nodes.count + 1)
        let initialNameCount = importedNames.count
        endStage(&preparationNanoseconds)

        func internImported(_ name: DiscoveredName) throws -> NameID {
            try Self.intern(
                name,
                names: &importedNames,
                index: &importedNameIndex
            )
        }

        for (offset, imported) in importValue.nodes.enumerated() {
            if offset & 0x0FFF == 0, Task.isCancelled {
                return .cancelled
            }
            let parentIndex = Int(imported.parent)
            guard importedNodes.indices.contains(parentIndex) else {
                throw TreeStoreError.invalidParent(NodeID(
                    rawValue: imported.parent
                ))
            }
            let parent = NodeID(rawValue: imported.parent)
            guard isTraversalContainer(importedNodes[parentIndex]) else {
                throw TreeStoreError.parentIsNotContainer(parent)
            }
            let id = NodeID(rawValue: UInt32(importedNodes.count))
            let entry = imported.entry
            let interningStartedAt = clock()
            let name = try internImported(entry.name)
            if timed {
                interningNanoseconds &+= clock() &- interningStartedAt
                clockReads &+= 2
            }
            var flags = entry.flags
            var reasons = imported.reasons
            if entry.reportedBytes == nil {
                flags.insert(.metadataUnavailable)
                reasons.insert(.unknownBytes)
            }
            let previousFirstChild = importedNodes[parentIndex].firstChild
            importedNodes[parentIndex].firstChild = id
            importedNodes.append(StoredNode(
                parent: parent,
                firstChild: nil,
                nextSibling: previousFirstChild,
                name: name,
                kind: entry.kind,
                reportedBytes: entry.reportedBytes,
                contributedBytes: entry.reportedBytes ?? 0,
                aggregateBytes: entry.reportedBytes ?? 0,
                lifecycle: .complete,
                flags: flags,
                reasons: reasons,
                ownReasons: reasons,
                storageIdentity: entry.storageIdentity
            ))
            importedInspectionIdentities.append(entry.inspectionIdentity)
        }
        endStage(&appendNanoseconds)
        appendNanoseconds &-= min(appendNanoseconds, interningNanoseconds)

        if importedNodes.count > 1 {
            // Sized once: a volume import can carry hundreds of thousands
            // of identities (every directory has one).
            var identityTotal = 0
            for node in importedNodes where node.storageIdentity != nil {
                identityTotal += 1
            }
            importedStorageOwners.reserveCapacity(identityTotal)
            for index in 1..<importedNodes.count {
                if index & 0x0FFF == 0, Task.isCancelled {
                    return .cancelled
                }
                guard let identity = importedNodes[index].storageIdentity else {
                    continue
                }
                identityEntries &+= 1
                let candidate = NodeID(rawValue: UInt32(index))
                guard let current = importedStorageOwners[identity] else {
                    importedStorageOwners[identity] = candidate
                    storageOwnerWriteCount += 1
                    importedNodes[index].flags.insert(.storageOwner)
                    continue
                }

                if importedNodes[index].kind.isContainer {
                    importedNodes[index].contributedBytes = 0
                    importedNodes[index].aggregateBytes = 0
                    importedNodes[index].flags.insert([
                        .storageReference,
                        .repeatedDirectory,
                    ])
                } else if Self.pathPrecedes(
                    candidate,
                    current,
                    nodes: importedNodes,
                    names: importedNames
                ) {
                    reassignments &+= 1
                    let currentIndex = Int(current.rawValue)
                    importedNodes[currentIndex].contributedBytes = 0
                    importedNodes[currentIndex].aggregateBytes = 0
                    importedNodes[currentIndex].flags.remove(.storageOwner)
                    importedNodes[currentIndex].flags.insert(.storageReference)
                    importedNodes[index].contributedBytes =
                        importedNodes[index].reportedBytes ?? 0
                    importedNodes[index].aggregateBytes =
                        importedNodes[index].contributedBytes
                    importedNodes[index].flags.insert(.storageOwner)
                    importedNodes[index].flags.remove(.storageReference)
                    importedStorageOwners[identity] = candidate
                    storageOwnerWriteCount += 1
                } else {
                    importedNodes[index].contributedBytes = 0
                    importedNodes[index].aggregateBytes = 0
                    importedNodes[index].flags.insert(.storageReference)
                }
            }
        }

        endStage(&ownershipNanoseconds)
        for index in importedNodes.indices {
            importedNodes[index].aggregateBytes =
                importedNodes[index].contributedBytes
        }
        if importedNodes.count > 1 {
            for index in stride(
                from: importedNodes.count - 1,
                through: 1,
                by: -1
            ) {
                if index & 0x0FFF == 0, Task.isCancelled {
                    return .cancelled
                }
                guard let parent = importedNodes[index].parent else {
                    throw TreeStoreError.invalidParent(NodeID(
                        rawValue: UInt32(index)
                    ))
                }
                let parentIndex = Int(parent.rawValue)
                let addition = importedNodes[index].aggregateBytes
                let (sum, overflow) = importedNodes[parentIndex].aggregateBytes
                    .addingReportingOverflow(addition)
                if overflow {
                    importedNodes[parentIndex].aggregateBytes = .max
                    importedNodes[parentIndex].flags.insert(.arithmeticOverflow)
                    importedNodes[parentIndex].reasons.insert(.arithmeticOverflow)
                } else {
                    importedNodes[parentIndex].aggregateBytes = sum
                }
                if !importedNodes[index].reasons.isEmpty {
                    importedNodes[parentIndex].reasons.formUnion(
                        importedNodes[index].reasons.union(.unknownDescendants)
                    )
                }
            }
        }
        importedNodes[0].lifecycle = .complete
        if Task.isCancelled { return .cancelled }
        endStage(&aggregationNanoseconds)

        nodes = importedNodes
        names = importedNames
        nameIndex = importedNameIndex
        storageOwners = importedStorageOwners
        inspectionIdentities = importedInspectionIdentities
        advanceRevision()
        var commitNanoseconds: UInt64 = 0
        endStage(&commitNanoseconds)
        if let attribution {
            let newNames = UInt64(importedNames.count - initialNameCount)
            let inserted = UInt64(importValue.nodes.count)
            attribution.record(TreeStoreInsertionAttributionSnapshot(
                insertedNodeCount: inserted,
                clockReadCount: clockReads,
                reusedNameCount: inserted - min(inserted, newNames),
                newNameCount: newNames,
                storedNameGrowthEventCount: 0,
                nameIndexGrowthEventCount: 0,
                validationAndPreparationNanoseconds: preparationNanoseconds,
                nameInterningNanoseconds: interningNanoseconds,
                nameKeyConstructionNanoseconds: 0,
                existingNameLookupNanoseconds: 0,
                newNameInsertionNanoseconds: 0,
                storedNameAppendNanoseconds: 0,
                nameIndexInsertionNanoseconds: 0,
                nodeAndInspectionAppendNanoseconds: appendNanoseconds,
                storageOwnershipNanoseconds: ownershipNanoseconds,
                storageIdentityEntryCount: identityEntries,
                storageNoIdentityEntryCount: inserted - min(inserted, identityEntries),
                storageFirstOwnerAssignmentCount: 0,
                storageExistingOwnerCount: 0,
                storageOwnerReassignmentCount: reassignments,
                storageOwnerRetentionCount: 0,
                storageNoIdentityNanoseconds: 0,
                storageMemberAppendNanoseconds: 0,
                storageOwnerLookupAndFirstAssignmentNanoseconds: 0,
                storageLaterOwnerComparisonAndReassignmentNanoseconds: 0,
                aggregateAndReasonPropagationNanoseconds: aggregationNanoseconds,
                revisionNanoseconds: commitNanoseconds,
                lifecycleNanoseconds: 0
            ))
        }
        return .completed(insertedNodes: importValue.nodes.count)
    }

    public func beginContainer(_ id: NodeID) throws {
        try markEnumerating(id)
        advanceRevision()
    }

    public func complete(_ id: NodeID, reasons newReasons: IncompletenessReasons = []) throws {
        try markComplete(id, reasons: newReasons)
        advanceRevision()
    }

    /// `complete` for each of `chain` in order, in one call; stops at the
    /// first that throws.
    func complete(_ chain: [(id: NodeID, reasons: IncompletenessReasons)]) throws {
        for node in chain { try complete(node.id, reasons: node.reasons) }
    }

    /// `beginContainer` without advancing the revision.
    private func markEnumerating(_ id: NodeID) throws {
        guard case .active = stateValue else { throw TreeStoreError.scanIsCancelling }
        let index = try index(for: id)
        guard isTraversalContainer(nodes[index]) else {
            throw TreeStoreError.parentIsNotContainer(id)
        }
        guard nodes[index].lifecycle == .discovered else {
            throw TreeStoreError.invalidLifecycleTransition(id)
        }
        nodes[index].lifecycle = .enumerating
    }

    /// `complete` without advancing the revision.
    private func markComplete(_ id: NodeID, reasons newReasons: IncompletenessReasons) throws {
        let index = try index(for: id)
        guard nodes[index].lifecycle != .complete else {
            throw TreeStoreError.invalidLifecycleTransition(id)
        }
        nodes[index].lifecycle = .complete
        nodes[index].reasons.formUnion(newReasons)
        nodes[index].ownReasons.formUnion(newReasons)
        if !newReasons.isEmpty, let parent = nodes[index].parent {
            propagateReasons(from: parent, reasons: newReasons.union(.unknownDescendants))
        }
    }

    public func record(_ id: NodeID) throws -> NodeRecord {
        let index = try index(for: id)
        return makeRecord(id: id, node: nodes[index])
    }

    private func isTraversalContainer(_ node: StoredNode) -> Bool {
        node.kind.isContainer || node.flags.contains(.followedSymbolicLink)
    }

    public func children(of id: NodeID) throws -> [NodeID] {
        let index = try index(for: id)
        var result: [NodeID] = []
        var child = nodes[index].firstChild
        while let current = child {
            result.append(current)
            child = nodes[Int(current.rawValue)].nextSibling
        }
        // Reversed in place: the links run newest first.
        result.reverse()
        return result
    }

    public func displayName(for id: NameID) -> String? {
        names.contains(id) ? names.display(Int(id.rawValue)) : nil
    }

    public func inspectionDescriptor(
        for id: NodeID
    ) throws -> (path: [[UInt8]], identity: AdapterInspectionIdentity) {
        let index = try index(for: id)
        guard let identity = inspectionIdentities[index] else {
            throw TreeStoreError.invalidNode(id)
        }
        return (path(to: id).dropFirst().map { $0 }, identity)
    }

    func summary() throws -> ScanSummary {
        guard !nodes.isEmpty else { throw QueryError.unknownNode }
        return ScanSummary(
            scan: scanID,
            revision: revisionValue,
            state: stateValue,
            root: makeRecord(id: rootID, node: nodes[0]),
            nodeCount: count,
            nodeIDLimit: nodes.count,
            unaccountedSpace: unaccountedSpaceValue
        )
    }

    func details(for id: NodeID) throws -> NodeDetails {
        guard isPresent(id) else { throw QueryError.unknownNode }
        let node = nodes[Int(id.rawValue)]
        var ancestry: [NodeID] = []
        var current: NodeID? = id
        while let value = current {
            ancestry.append(value)
            current = nodes[Int(value.rawValue)].parent
        }
        return NodeDetails(
            scan: scanID,
            revision: revisionValue,
            record: makeRecord(id: id, node: node),
            displayName: names.display(Int(node.name.rawValue)),
            ancestry: ancestry.reversed()
        )
    }

    /// For each of the gathered and the operated collections, the members of
    /// `candidates` that are in its `exact` set or below a node in its
    /// `directories`, following stored parents, in the set's iteration order.
    /// One parent walk per candidate answers both, and only while a collection
    /// with folders is unanswered: a collection without folders is never
    /// walked for.
    func coverage(
        of candidates: Set<NodeID>,
        gathered: (exact: Set<NodeID>, directories: Set<NodeID>),
        operated: (exact: Set<NodeID>, directories: Set<NodeID>)
    ) -> (gathered: [NodeID], operated: [NodeID]) {
        var covered: (gathered: [NodeID], operated: [NodeID]) = ([], [])
        for candidate in candidates {
            var inGathered = gathered.exact.contains(candidate)
            var inOperated = operated.exact.contains(candidate)
            var current: NodeID? = candidate
            while (!inGathered && !gathered.directories.isEmpty) || (!inOperated && !operated.directories.isEmpty),
                  let value = current, nodes.indices.contains(Int(value.rawValue)) {
                if !inGathered { inGathered = gathered.directories.contains(value) }
                if !inOperated { inOperated = operated.directories.contains(value) }
                current = nodes[Int(value.rawValue)].parent
            }
            if inGathered { covered.gathered.append(candidate) }
            if inOperated { covered.operated.append(candidate) }
        }
        return covered
    }

    @discardableResult
    public func finishSuccess(unaccountedSpace: UnaccountedSpaceRecord?) -> Revision {
        guard case .active = stateValue else { return revisionValue }
        unaccountedSpaceValue = unaccountedSpace
        stateValue = .completed
        advanceRevision()
        return revisionValue
    }

    /// Resolves root-relative comparison paths against a completed snapshot.
    /// Returns nil for any other state: an active arena can still change, and
    /// a stale or ended result has nothing left to judge.
    package func resolveChangePaths(_ paths: [[[UInt8]]]) -> [SnapshotPathResolution]? {
        guard stateValue == .completed else { return nil }
        return paths.map { components in
            var current = rootID
            var chain = [changePathNode(current)]
            chain.reserveCapacity(components.count + 1)
            for component in components {
                guard nodes[Int(current.rawValue)].kind.isContainer,
                      let child = changeLookupChild(of: current, named: component) else {
                    return SnapshotPathResolution(chain: chain, resolvesFully: false)
                }
                current = child
                chain.append(changePathNode(child))
            }
            return SnapshotPathResolution(chain: chain, resolvesFully: true)
        }
    }

    /// Child-name entries currently indexed for change-path resolution.
    package var changeLookupIndexedEntryCount: Int { changeLookupIndexedEntries }

    /// Lowers the index budget so a test can exceed it with a small directory.
    package func setChangeLookupIndexLimit(_ limit: Int) { changeLookupIndexLimit = limit }

    private func changePathNode(_ id: NodeID) -> SnapshotPathNode {
        let node = nodes[Int(id.rawValue)]
        return SnapshotPathNode(
            id: id,
            kind: node.kind,
            contributedBytes: node.contributedBytes,
            aggregateBytes: node.aggregateBytes,
            flags: node.flags
        )
    }

    private func changeLookupChild(of parent: NodeID, named component: [UInt8]) -> NodeID? {
        if let index = changeLookupIndexes[parent] { return index[component[...]] }
        // Siblings are linked newest first; keep the first-inserted entry
        // if an adapter ever reports two equal comparison names.
        var width = 0
        var match: NodeID?
        var child = nodes[Int(parent.rawValue)].firstChild
        while let current = child {
            let node = nodes[Int(current.rawValue)]
            width += 1
            if names.comparison(Int(node.name.rawValue)).elementsEqual(component) {
                match = current
            }
            child = node.nextSibling
        }
        // simplified: a directory wider than the budget is never indexed, so
        // each name resolved in it costs this one scan of its siblings. If
        // batches of names in such directories matter, resolve a batch's
        // names for one directory in a single scan.
        guard width <= changeLookupIndexLimit else { return match }
        var index: [ArraySlice<UInt8>: NodeID] = [:]
        index.reserveCapacity(width)
        child = nodes[Int(parent.rawValue)].firstChild
        while let current = child {
            let node = nodes[Int(current.rawValue)]
            index[names.comparison(Int(node.name.rawValue))] = current
            child = node.nextSibling
        }
        if changeLookupIndexedEntries + index.count > changeLookupIndexLimit {
            changeLookupIndexes.removeAll(keepingCapacity: false)
            changeLookupIndexedEntries = 0
        }
        changeLookupIndexes[parent] = index
        changeLookupIndexedEntries += index.count
        return match
    }

    @discardableResult
    public func markStale() -> Revision {
        guard stateValue == .completed else { return revisionValue }
        stateValue = .stale
        advanceRevision()
        return revisionValue
    }

    @discardableResult
    public func requestCancellation(_ reason: CancellationReason = .requested) -> Revision {
        guard case .active = stateValue else { return revisionValue }
        stateValue = .cancelling(reason)
        advanceRevision()
        return revisionValue
    }

    @discardableResult
    public func finishCancellation() -> Revision {
        guard case let .cancelling(reason) = stateValue else { return revisionValue }
        for index in nodes.indices where nodes[index].lifecycle != .complete {
            nodes[index].lifecycle = .complete
            nodes[index].flags.insert(.cancelled)
            nodes[index].reasons.insert(.cancelled)
            nodes[index].ownReasons.insert(.cancelled)
        }
        if !nodes.isEmpty {
            nodes[0].reasons.insert(.cancelled)
            nodes[0].ownReasons.insert(.cancelled)
        }
        stateValue = .cancelled(reason)
        advanceRevision()
        return revisionValue
    }

    /// The terminal state a runner asks the store to commit.
    enum TraversalOutcome: Sendable {
        case cancellation(CancellationReason)
        case failure(ScanFatalError)
        case success(unaccountedSpace: UnaccountedSpaceRecord?)
    }

    /// Commits a traversal's terminal state in one actor turn and returns the
    /// state committed. A cancellation the store has already accepted wins
    /// over the runner's outcome, so an event built from the result always
    /// matches the store; once committed, later cancellation is refused.
    ///
    /// `issues` and `followedTargets` are the traversal's, for a later folder
    /// rescan of the result.
    func finishTraversal(
        _ outcome: TraversalOutcome,
        issues: [NodeID: [EntryIssue]] = [:],
        followedTargets: [NodeID: StorageIdentity] = [:]
    ) -> (state: CoreScanState, revision: Revision) {
        self.issues = issues
        self.followedTargets = followedTargets
        switch (stateValue, outcome) {
        case (.cancelling, _):
            finishCancellation()
        case let (.active, .cancellation(reason)):
            requestCancellation(reason)
            finishCancellation()
        case let (.active, .failure(error)):
            finishFailure(error)
        case let (.active, .success(unaccountedSpace)):
            finishSuccess(unaccountedSpace: unaccountedSpace)
        case (.completed, _), (.stale, _), (.cancelled, _), (.failed, _):
            break
        }
        return (stateValue, revisionValue)
    }

    @discardableResult
    public func finishFailure(_ error: ScanFatalError) -> Revision {
        for index in nodes.indices where nodes[index].lifecycle != .complete {
            nodes[index].lifecycle = .complete
            nodes[index].reasons.insert(.unknownDescendants)
            nodes[index].ownReasons.insert(.unknownDescendants)
        }
        if !nodes.isEmpty {
            nodes[0].reasons.insert(.unknownDescendants)
            nodes[0].ownReasons.insert(.unknownDescendants)
        }
        stateValue = .failed(error)
        advanceRevision()
        return revisionValue
    }

    public func snapshot() -> TreeSnapshot {
        let records = nodes.indices.map { offset in
            makeRecord(id: NodeID(rawValue: UInt32(offset)), node: nodes[offset])
        }
        return TreeSnapshot(
            scan: scanID,
            revision: revisionValue,
            state: stateValue,
            root: rootID,
            records: records,
            nameArena: names,
            unaccountedSpace: unaccountedSpaceValue,
            firstChildren: nodes.map(\.firstChild),
            nextSiblings: nodes.map(\.nextSibling)
        )
    }

    /// Builds the bounded-depth app presentation directly from actor-owned
    /// storage. This avoids copying the entire arena when a scan contains
    /// millions of nodes. Hidden depth is intentionally qualitative here: the
    /// app needs to know that more levels exist, not walk every hidden node to
    /// measure them during an interactive refresh.
    ///
    /// `previous` is returned unchanged when this store made it at its current
    /// revision with the same arguments: the revision advances with every
    /// change of what a page reads (the nodes, names, state and unaccounted
    /// space), so it is the page a new projection would make.
    public func presentationPage(
        focusedNode: NodeID,
        visibleDepth: Int,
        listVisibleDepth: Int? = nil,
        hierarchySmallObjectFractionThreshold: Double = SmallObjectAggregator.defaultFractionThreshold,
        listPageSize: Int,
        listAscending: Bool = false,
        reusing previous: ScanPresentationPage? = nil
    ) throws -> ScanPresentationPage {
        _ = try index(for: focusedNode)
        let listVisibleDepth = listVisibleDepth ?? visibleDepth
        let arguments = PresentationArguments(focusedNode: focusedNode, visibleDepth: visibleDepth,
            listVisibleDepth: listVisibleDepth,
            hierarchySmallObjectFractionThreshold: hierarchySmallObjectFractionThreshold,
            listPageSize: listPageSize, listAscending: listAscending)
        // simplified: a page is reused whole, so another list order or list
        // depth projects the hierarchy again too, though only the list reads
        // them. Ranking the list was over 99% of a page's projection on
        // a 3,004-node tree; hold the hierarchy apart if that changes.
        if let previous, previous.summary.scan == scanID, previous.summary.revision == revisionValue,
           previous.arguments == arguments {
            return previous
        }
        presentationProjectionCount += 1
        let clock = ContinuousClock()
        let startedAt = clock.now

        func hierarchyItem(
            _ id: NodeID,
            depth: Int,
            hasHiddenDescendants: Bool,
            hiddenDescendantDepth: Int
        ) -> HierarchyItem {
            let node = nodes[Int(id.rawValue)]
            return HierarchyItem(
                record: makeRecord(id: id, node: node),
                displayName: names.display(Int(node.name.rawValue)),
                comparisonName: Array(names.comparison(Int(node.name.rawValue))),
                depth: depth,
                hasHiddenDescendants: hasHiddenDescendants,
                hiddenDescendantDepth: hiddenDescendantDepth
            )
        }

        var aggregates: [SmallObjectAggregateItem] = []
        presentationQueue.removeAll(keepingCapacity: true)
        Self.append((focusedNode, false, 0), to: &presentationQueue, counting: &presentationQueueAllocationCount)
        var cursor = 0
        while cursor < presentationQueue.count {
            let (id, _, depth) = presentationQueue[cursor]
            cursor += 1
            let node = nodes[Int(id.rawValue)]
            let hasChildren = node.firstChild != nil
            projectedChildren.removeAll(keepingCapacity: true)
            var smallCount = 0
            var firstSmall: NodeID?
            var smallBytes: UInt64 = 0
            var smallOverflow = false
            var smallIncomplete = false
            var expansionFits = depth < visibleDepth

            if expansionFits {
                let focusedBytes = nodes[Int(focusedNode.rawValue)].aggregateBytes
                var child = node.firstChild
                while let current = child {
                    let childNode = nodes[Int(current.rawValue)]
                    let isSmall = focusedBytes > 0
                        && Double(childNode.aggregateBytes) / Double(focusedBytes)
                            < hierarchySmallObjectFractionThreshold
                    if isSmall {
                        smallCount += 1
                        if firstSmall.map({ isMemberBefore(current, $0) }) ?? true {
                            firstSmall = current
                        }
                        let sum = smallBytes.addingReportingOverflow(childNode.aggregateBytes)
                        if sum.overflow {
                            smallBytes = .max
                            smallOverflow = true
                        } else if !smallOverflow {
                            smallBytes = sum.partialValue
                        }
                        smallIncomplete = smallIncomplete
                            || childNode.lifecycle != .complete || !childNode.reasons.isEmpty
                    } else if projectedChildren.count < Self.presentationItemLimit {
                        Self.append(current, to: &projectedChildren, counting: &projectedChildrenAllocationCount)
                    } else {
                        expansionFits = false
                    }
                    child = childNode.nextSibling
                }
                if smallCount == 1, let firstSmall {
                    Self.append(firstSmall, to: &projectedChildren, counting: &projectedChildrenAllocationCount)
                }
                let aggregateCount = smallCount >= 2 ? 1 : 0
                // Every node visited before this one is an item, and every
                // node still queued from earlier siblings becomes one.
                let queuedCount = presentationQueue.count - cursor
                expansionFits = expansionFits
                    && cursor - 1 + queuedCount + aggregates.count
                        + projectedChildren.count + aggregateCount
                        < Self.presentationItemLimit
            }

            presentationQueue[cursor - 1].hasHiddenDescendants =
                hasChildren && (!expansionFits || depth >= visibleDepth)
            guard expansionFits else { continue }
            for child in projectedChildren {
                Self.append((child, false, depth + 1), to: &presentationQueue,
                            counting: &presentationQueueAllocationCount)
            }
            if smallCount >= 2, let firstSmall {
                aggregates.append(SmallObjectAggregateItem(
                    id: firstSmall,
                    parent: id,
                    depth: depth + 1,
                    memberCount: smallCount,
                    bytes: smallBytes,
                    incomplete: smallIncomplete,
                    arithmeticOverflow: smallOverflow
                ))
            }
        }

        // The items, sized once now the walk has counted them.
        var items: [HierarchyItem] = []
        Self.reserve(presentationQueue.count, in: &items, counting: &hierarchyItemsAllocationCount)
        for (id, hasHiddenDescendants, depth) in presentationQueue {
            Self.append(hierarchyItem(
                id,
                depth: depth,
                hasHiddenDescendants: hasHiddenDescendants,
                hiddenDescendantDepth: hasHiddenDescendants ? 1 : 0
            ), to: &items, counting: &hierarchyItemsAllocationCount)
        }

        breadcrumbAncestors.removeAll(keepingCapacity: true)
        var ancestor: NodeID? = focusedNode
        while let current = ancestor {
            Self.append(current, to: &breadcrumbAncestors, counting: &breadcrumbAncestorsAllocationCount)
            ancestor = nodes[Int(current.rawValue)].parent
        }
        // Sized once: `enumerated().map` grows its array from empty where
        // the package's macOS deployment target leaves `EnumeratedSequence`
        // a plain sequence.
        var breadcrumbs: [HierarchyItem] = []
        Self.reserve(breadcrumbAncestors.count, in: &breadcrumbs, counting: &breadcrumbsAllocationCount)
        for (offset, id) in breadcrumbAncestors.reversed().enumerated() {
            Self.append(hierarchyItem(
                id,
                depth: offset,
                hasHiddenDescendants: false,
                hiddenDescendantDepth: 0
            ), to: &breadcrumbs, counting: &breadcrumbsAllocationCount)
        }

        let focusedBytes = nodes[Int(focusedNode.rawValue)].aggregateBytes
        let focusedName = names.display(Int(nodes[Int(focusedNode.rawValue)].name.rawValue))
        var focusedSmallCount = 0
        var focusedFirstSmall: NodeID?
        var focusedSmallBytes: UInt64 = 0
        var focusedSmallOverflow = false
        var focusedSmallIncomplete = false
        var focusedChild = nodes[Int(focusedNode.rawValue)].firstChild
        while let current = focusedChild {
            let node = nodes[Int(current.rawValue)]
            if focusedBytes > 0,
               Double(node.aggregateBytes) / Double(focusedBytes)
                   < SmallObjectAggregator.defaultFractionThreshold {
                focusedSmallCount += 1
                if focusedFirstSmall.map({ isMemberBefore(current, $0) }) ?? true {
                    focusedFirstSmall = current
                }
                let sum = focusedSmallBytes.addingReportingOverflow(node.aggregateBytes)
                if sum.overflow {
                    focusedSmallBytes = .max
                    focusedSmallOverflow = true
                } else if !focusedSmallOverflow {
                    focusedSmallBytes = sum.partialValue
                }
                focusedSmallIncomplete = focusedSmallIncomplete
                    || node.lifecycle != .complete || !node.reasons.isEmpty
            }
            focusedChild = node.nextSibling
        }
        let focusedAggregate: SmallObjectAggregateItem? = if focusedSmallCount >= 2,
                                                             let focusedFirstSmall {
            SmallObjectAggregateItem(
                id: focusedFirstSmall,
                parent: focusedNode,
                depth: 1,
                memberCount: focusedSmallCount,
                bytes: focusedSmallBytes,
                incomplete: focusedSmallIncomplete,
                arithmeticOverflow: focusedSmallOverflow
            )
        } else {
            nil
        }
        func isFocusedSmall(_ id: NodeID) -> Bool {
            let node = nodes[Int(id.rawValue)]
            return focusedBytes > 0
                && Double(node.aggregateBytes) / Double(focusedBytes)
                    < SmallObjectAggregator.defaultFractionThreshold
        }

        // Smaller Objects ranks as its first member, a small child of the
        // focus, which the list never offers as a node.
        let aggregateID = focusedAggregate?.id
        func candidateBytes(_ id: NodeID) -> UInt64 {
            if id == aggregateID, let focusedAggregate { return focusedAggregate.bytes }
            return nodes[Int(id.rawValue)].aggregateBytes
        }
        // Only breaks size ties, in the same order whatever the UI language.
        // Formatted once, at the first tie that needs it.
        lazy var aggregateName = ProductMessage(.chart_smaller_items_in, arguments: ["name": focusedName]).english
        func candidateName(_ id: NodeID) -> String {
            id == aggregateID ? aggregateName : names.display(Int(nodes[Int(id.rawValue)].name.rawValue))
        }
        func comesBefore(_ lhs: NodeID, _ rhs: NodeID) -> Bool {
            presentationComparisonCount += 1
            let leftBytes = candidateBytes(lhs)
            let rightBytes = candidateBytes(rhs)
            if leftBytes != rightBytes {
                return listAscending ? leftBytes < rightBytes : leftBytes > rightBytes
            }
            // Two nodes' names are compared in place.
            if lhs != aggregateID, rhs != aggregateID {
                let order = names.displayOrder(
                    Int(nodes[Int(lhs.rawValue)].name.rawValue),
                    Int(nodes[Int(rhs.rawValue)].name.rawValue)
                )
                if order != 0 { return order < 0 }
                return lhs < rhs
            }
            let leftName = candidateName(lhs)
            let rightName = candidateName(rhs)
            if leftName != rightName { return leftName < rightName }
            return lhs < rhs
        }
        listRanking.reset(capacity: listPageSize, filler: focusedNode)
        func retainForList(_ id: NodeID) {
            listRanking.offer(id, by: comesBefore)
        }

        if listVisibleDepth > 0, let focusedAggregate { retainForList(focusedAggregate.id) }

        var totalListCount = 0
        func visitListDescendants(of id: NodeID, depth: Int) {
            guard depth < listVisibleDepth else { return }
            var child = nodes[Int(id.rawValue)].firstChild
            while let current = child {
                if totalListCount < Int.max { totalListCount += 1 }
                if id != focusedNode || focusedAggregate == nil || !isFocusedSmall(current) {
                    retainForList(current)
                }
                visitListDescendants(of: current, depth: depth + 1)
                child = nodes[Int(current.rawValue)].nextSibling
            }
        }
        visitListDescendants(of: focusedNode, depth: 0)

        parentPaths.removeAll(keepingCapacity: true)
        var listHasAggregate = false
        let listEntries = listRanking.map { id in
            if id == aggregateID, let focusedAggregate {
                listHasAggregate = true
                return PresentationListEntry.smallObjectAggregate(focusedAggregate)
            }
            let node = nodes[Int(id.rawValue)]
            let metadata = presentationMetadata(for: id, focusedNode: focusedNode, parents: &parentPaths)
            return PresentationListEntry.item(ListItem(
                record: makeRecord(id: id, node: node),
                displayName: names.display(Int(node.name.rawValue)),
                presentationDepth: metadata.depth,
                relativeParentPath: metadata.relativeParentPath
            ))
        }
        // Sized once: every entry but Smaller Objects is an item.
        var listItems: [ListItem] = []
        Self.reserve(listEntries.count - (listHasAggregate ? 1 : 0), in: &listItems,
                     counting: &listItemsAllocationCount)
        for case let .item(item) in listEntries {
            Self.append(item, to: &listItems, counting: &listItemsAllocationCount)
        }
        let root = makeRecord(id: rootID, node: nodes[0])
        return ScanPresentationPage(
            summary: ScanSummary(
                scan: scanID,
                revision: revisionValue,
                state: stateValue,
                root: root,
                nodeCount: count,
                nodeIDLimit: nodes.count,
                unaccountedSpace: unaccountedSpaceValue
            ),
            hierarchy: HierarchyPage(
                scan: scanID,
                revision: revisionValue,
                focusedNode: focusedNode,
                breadcrumbs: breadcrumbs,
                items: items,
                smallObjectAggregates: aggregates,
                unaccountedSpace: unaccountedSpaceValue
            ),
            totalListCount: totalListCount,
            listEntries: listEntries,
            listItems: listItems,
            projectionDuration: startedAt.duration(to: clock.now),
            arguments: arguments
        )
    }

    public func smallObjectMemberPage(
        focusedNode: NodeID,
        parent: NodeID,
        aggregateID: NodeID,
        pageSize: Int,
        pageIndex: Int,
        fractionThreshold: Double = SmallObjectAggregator.defaultFractionThreshold,
        expectedRevision: Revision? = nil
    ) throws -> SmallObjectMemberPage {
        guard pageSize > 0, pageSize <= 1_000, pageIndex >= 0,
              fractionThreshold.isFinite, fractionThreshold > 0, fractionThreshold <= 1 else {
            throw QueryError.invalidQuery
        }
        if let expectedRevision, expectedRevision != revisionValue { throw QueryError.querySnapshotExpired }
        _ = try index(for: focusedNode)
        _ = try index(for: parent)
        var ancestor: NodeID? = parent
        while let value = ancestor, value != focusedNode { ancestor = nodes[Int(value.rawValue)].parent }
        guard ancestor == focusedNode else { throw QueryError.invalidQuery }
        let focusedBytes = nodes[Int(focusedNode.rawValue)].aggregateBytes
        // An aggregate's members are sorted once for its revision; its
        // other pages are taken from them. Another aggregate's
        // or revision's members refill the held ones.
        let key = (revisionValue, focusedNode, parent, fractionThreshold)
        let held = heldMembersKey.map { $0 == key } ?? false
        if !held { heldMembers.removeAll(keepingCapacity: true) }
        var child = held ? nil : nodes[Int(parent.rawValue)].firstChild
        while let current = child {
            let node = nodes[Int(current.rawValue)]
            if focusedBytes > 0,
               Double(node.aggregateBytes) / Double(focusedBytes)
                   < fractionThreshold {
                Self.append(current, to: &heldMembers, counting: &heldMembersAllocationCount)
            }
            child = node.nextSibling
        }
        func memberBefore(_ lhs: NodeID, _ rhs: NodeID) -> Bool {
            memberComparisonCount += 1
            return isMemberBefore(lhs, rhs)
        }
        if !held {
            heldMembers.sort(by: memberBefore)
            heldMembersKey = key
        }
        let members = heldMembers
        guard members.count >= 2, members.first == aggregateID else {
            throw QueryError.querySnapshotExpired
        }
        let offset = pageIndex.multipliedReportingOverflow(by: pageSize)
        guard !offset.overflow else { throw QueryError.invalidQuery }
        let lower = min(members.count, offset.partialValue)
        let upper = min(members.count, lower + pageSize)
        parentPaths.removeAll(keepingCapacity: true)
        let pageItems = members[lower..<upper].map { id in
            let node = nodes[Int(id.rawValue)]
            let metadata = presentationMetadata(for: id, focusedNode: focusedNode, parents: &parentPaths)
            return ListItem(
                record: makeRecord(id: id, node: node),
                displayName: names.display(Int(node.name.rawValue)),
                presentationDepth: metadata.depth,
                relativeParentPath: metadata.relativeParentPath
            )
        }
        return SmallObjectMemberPage(
            scan: scanID,
            revision: revisionValue,
            aggregateID: aggregateID,
            parent: parent,
            pageIndex: pageIndex,
            totalCount: members.count,
            items: pageItems
        )
    }

    /// Reads only one sibling chain. A bounded ranking retains the next page
    /// plus one lookahead ID in order, independent of width and page number.
    /// No full TreeSnapshot, sorted sibling copy or descendant projection is
    /// needed. The siblings after a page's end are held, unsorted, for the
    /// page after it.
    public func treeChildren(_ query: TreeChildrenQuery) throws -> TreeChildrenPage {
        guard query.scan == scanID else { throw QueryError.unknownScan }
        guard query.pageSize > 0 else { throw QueryError.invalidQuery }
        try checkTreeRevision(query.expectedRevision)
        try checkTreeScope(root: query.root, node: query.parent)
        if let cursor = query.cursor {
            guard cursor.scan == scanID, cursor.root == query.root,
                  cursor.parent == query.parent, cursor.sort == query.sort else {
                throw QueryError.invalidQuery
            }
            try checkTreeRevision(cursor.revision)
            guard nodes.indices.contains(Int(cursor.after.rawValue)),
                  nodes[Int(cursor.after.rawValue)].parent == query.parent else {
                throw QueryError.invalidQuery
            }
        }
        let pageSize = min(query.pageSize, 1_000)
        let capacity = pageSize + 1
        func before(_ lhs: NodeID, _ rhs: NodeID) -> Bool {
            treeComparisonCount += 1
            let left = nodes[Int(lhs.rawValue)]
            let right = nodes[Int(rhs.rawValue)]
            switch query.sort.field {
            case .size, .percentOfParent:
                if left.aggregateBytes != right.aggregateBytes {
                    return query.sort.ascending
                        ? left.aggregateBytes < right.aggregateBytes
                        : left.aggregateBytes > right.aggregateBytes
                }
            case .name:
                let order = names.displayOrder(
                    Int(left.name.rawValue),
                    Int(right.name.rawValue)
                )
                if order != 0 {
                    return query.sort.ascending ? order < 0 : order > 0
                }
            }
            return lhs < rhs
        }
        treeRanking.reset(capacity: capacity, filler: query.parent)
        // The page after the last one, at its revision, ranks only the
        // siblings held after its cursor; any other page walks the chain,
        // comparing each sibling with its cursor. Either holds the siblings
        // its ranking turns away, which are all after its own end.
        let held = treeRestCursor
        treeRestCursor = nil
        var totalCount = 0
        if let cursor = query.cursor, let held, held.cursor == cursor, cursor.revision == revisionValue {
            totalCount = held.totalCount
            var kept = 0
            for index in treeRest.indices {
                try Task.checkCancellation()
                // At most one sibling leaves for each offered, so `kept`
                // never passes the one just read.
                if let leaving = treeRanking.offer(treeRest[index], by: before) {
                    treeRest[kept] = leaving
                    kept += 1
                }
            }
            treeRest.removeLast(treeRest.count - kept)
        } else {
            treeRest.removeAll(keepingCapacity: true)
            var child = nodes[Int(query.parent.rawValue)].firstChild
            while let id = child {
                try Task.checkCancellation()
                totalCount += 1
                child = nodes[Int(id.rawValue)].nextSibling
                if let after = query.cursor?.after, !before(after, id) { continue }
                if let leaving = treeRanking.offer(id, by: before) { treeRest.append(leaving) }
            }
        }
        let hasMore = treeRanking.count > pageSize
        let rows = treeRanking.prefix(pageSize)
        let next = hasMore ? rows.last.map {
            TreePageCursor(scan: scanID, revision: revisionValue, root: query.root,
                           parent: query.parent, sort: query.sort, after: $0)
        } : nil
        if let next {
            treeRest.append(treeRanking[pageSize]) // the lookahead row
            treeRestCursor = (next, totalCount)
        }
        return TreeChildrenPage(
            scan: scanID, revision: revisionValue, root: query.root,
            parent: treeRow(query.parent, root: query.root), sort: query.sort,
            totalCount: totalCount,
            items: rows.map { treeRow($0, root: query.root) }, nextCursor: next
        )
    }

    public func treeAncestors(
        root: NodeID, node: NodeID, expectedRevision: Revision? = nil
    ) throws -> TreeAncestorPath {
        try checkTreeRevision(expectedRevision)
        try checkTreeScope(root: root, node: node)
        var items: [TreeRow] = []
        var current = node
        while true {
            try Task.checkCancellation()
            items.append(treeRow(current, root: root))
            if current == root { break }
            // Scope validation established an unbroken chain to root.
            current = nodes[Int(current.rawValue)].parent!
        }
        return TreeAncestorPath(scan: scanID, revision: revisionValue, root: root,
                                node: node, items: items.reversed())
    }

    /// While the scan runs, a tree reads its newest state: an earlier revision
    /// of it, such as the displayed result's, is served at the current one,
    /// since the scan only adds to it.
    /// No snapshot is copied. An ended scan's revisions stay exact.
    private func checkTreeRevision(_ expected: Revision?) throws {
        guard let expected, expected != revisionValue else { return }
        switch stateValue {
        case .active, .cancelling:
            if expected < revisionValue { return }
        case .completed, .stale, .cancelled, .failed:
            break
        }
        throw QueryError.querySnapshotExpired
    }

    private func checkTreeScope(root: NodeID, node: NodeID) throws {
        guard isPresent(root), isPresent(node) else { throw QueryError.unknownNode }
        var current: NodeID? = node
        while let id = current {
            try Task.checkCancellation()
            if id == root { return }
            current = nodes[Int(id.rawValue)].parent
        }
        throw QueryError.invalidQuery
    }

    private func treeRow(_ id: NodeID, root: NodeID) -> TreeRow {
        let node = nodes[Int(id.rawValue)]
        let denominator = nodes[Int((id == root ? id : node.parent!).rawValue)]
        return TreeRow(
            record: makeRecord(id: id, node: node),
            displayName: names.display(Int(node.name.rawValue)),
            hasChildren: node.firstChild != nil,
            parentWeight: denominator.flags.contains(.arithmeticOverflow)
                ? nil : denominator.aggregateBytes
        )
    }

    private func isMemberBefore(_ lhs: NodeID, _ rhs: NodeID) -> Bool {
        let left = nodes[Int(lhs.rawValue)]
        let right = nodes[Int(rhs.rawValue)]
        if left.aggregateBytes != right.aggregateBytes {
            return left.aggregateBytes > right.aggregateBytes
        }
        return lhs < rhs
    }

    /// Siblings share their parent's answer: `parents` holds it, by parent,
    /// for the other rows of the same page.
    private func presentationMetadata(
        for id: NodeID,
        focusedNode: NodeID,
        parents: inout [NodeID: (depth: Int, relativeParentPath: String)]
    ) -> (depth: Int, relativeParentPath: String) {
        let rowParent = id == focusedNode ? nil : nodes[Int(id.rawValue)].parent
        if let rowParent, let known = parents[rowParent] { return known }
        parentPathCount += 1
        parentNames.removeAll(keepingCapacity: true)
        var depth = 0
        var current: NodeID? = id
        while let value = current, value != focusedNode {
            depth += 1
            let parent = nodes[Int(value.rawValue)].parent
            if let parent, parent != focusedNode {
                let parentNode = nodes[Int(parent.rawValue)]
                parentNames.append(names.display(Int(parentNode.name.rawValue)))
            }
            current = parent
        }
        let metadata = (depth: depth, relativeParentPath: parentNames.reversed().joined(separator: "/"))
        if let rowParent {
            let capacity = parents.capacity
            parents[rowParent] = metadata
            if parents.capacity != capacity { parentPathTableAllocationCount += 1 }
        }
        return metadata
    }

    /// Appends to a working buffer, or a page's array, counting
    /// its allocations, fresh or grown.
    private static func append<Element>(
        _ element: Element,
        to buffer: inout [Element],
        counting allocations: inout Int
    ) {
        let capacity = buffer.capacity
        buffer.append(element)
        if buffer.capacity != capacity { allocations += 1 }
    }

    /// Gives an array the page hands to the caller its known count before
    /// it is filled, counting its allocation.
    private static func reserve<Element>(
        _ count: Int,
        in buffer: inout [Element],
        counting allocations: inout Int
    ) {
        let capacity = buffer.capacity
        buffer.reserveCapacity(count)
        if buffer.capacity != capacity { allocations += 1 }
    }

    private func index(for id: NodeID) throws -> Int {
        let index = Int(id.rawValue)
        guard isPresent(id) else { throw TreeStoreError.invalidNode(id) }
        return index
    }

    /// Whether `id` names an entry. One a folder rescan removed keeps its
    /// slot, without a parent, so its ID is never another entry's.
    private func isPresent(_ id: NodeID) -> Bool {
        let index = Int(id.rawValue)
        return nodes.indices.contains(index) && (index == 0 || nodes[index].parent != nil)
    }

    private func intern(_ name: DiscoveredName) throws -> NameID {
        try Self.intern(name, names: &names, index: &nameIndex)
    }

    /// Finds or adds `name`, hashing and comparing its bytes in place, with
    /// no key object. Once every UInt32 identifier is used,
    /// existing names stay reusable and a new one reports capacity
    /// exhaustion.
    private static func intern(
        _ name: DiscoveredName,
        names: inout NameArena,
        index: inout NameIndex
    ) throws -> NameID {
        try name.withBytes { display, comparison in
            let hash = NameIndex.hash(comparison)
            guard names.count <= Int(UInt32.max) else {
                if let existing = index.probe(
                    hash: hash,
                    display: display,
                    comparison: comparison,
                    in: names
                ).found {
                    return existing
                }
                throw TreeStoreError.capacityExceeded
            }
            index.reserveOneMore(in: names)
            let probe = index.probe(
                hash: hash,
                display: display,
                comparison: comparison,
                in: names
            )
            if let existing = probe.found { return existing }
            let id = names.append(display: display, comparison: comparison)
            index.insert(id, hash: hash, at: probe.slot)
            return id
        }
    }

    /// Mirrors `assignStorageOwnership` only for the explicitly requested
    /// developer-attribution path. The ordinary insertion path remains free
    /// of clock reads and conditional measurement work.
    private func attributedAssignStorageOwnership(
        _ identity: StorageIdentity?,
        toCandidate candidate: NodeID,
        startedAt: UInt64,
        pending: inout PendingAddition
    ) -> AttributedStorageOwnershipSample {
        guard let identity else {
            let endedAt = DispatchTime.now().uptimeNanoseconds
            return AttributedStorageOwnershipSample(
                identityEntryCount: 0,
                noIdentityEntryCount: 1,
                firstOwnerAssignmentCount: 0,
                existingOwnerCount: 0,
                ownerReassignmentCount: 0,
                ownerRetentionCount: 0,
                clockReadCount: 1,
                noIdentityNanoseconds: endedAt - startedAt,
                ownerLookupAndFirstAssignmentNanoseconds: 0,
                laterOwnerComparisonAndReassignmentNanoseconds: 0,
                endedAt: endedAt
            )
        }
        let candidateIndex = Int(candidate.rawValue)

        if let current = storageOwners[identity] {
            let ownerLookupEndedAt = DispatchTime.now().uptimeNanoseconds
            let reassigned = applyAttributedExistingStorageOwnership(
                identity,
                current: current,
                candidate: candidate,
                pending: &pending
            )

            let endedAt = DispatchTime.now().uptimeNanoseconds
            return AttributedStorageOwnershipSample(
                identityEntryCount: 1,
                noIdentityEntryCount: 0,
                firstOwnerAssignmentCount: 0,
                existingOwnerCount: 1,
                ownerReassignmentCount: reassigned ? 1 : 0,
                ownerRetentionCount: reassigned ? 0 : 1,
                clockReadCount: 2,
                noIdentityNanoseconds: 0,
                ownerLookupAndFirstAssignmentNanoseconds:
                    ownerLookupEndedAt - startedAt,
                laterOwnerComparisonAndReassignmentNanoseconds:
                    endedAt - ownerLookupEndedAt,
                endedAt: endedAt
            )
        }

        storageOwners[identity] = candidate
        storageOwnerWriteCount += 1
        nodes[candidateIndex].flags.insert(.storageOwner)
        let endedAt = DispatchTime.now().uptimeNanoseconds
        return AttributedStorageOwnershipSample(
            identityEntryCount: 1,
            noIdentityEntryCount: 0,
            firstOwnerAssignmentCount: 1,
            existingOwnerCount: 0,
            ownerReassignmentCount: 0,
            ownerRetentionCount: 0,
            clockReadCount: 1,
            noIdentityNanoseconds: 0,
            ownerLookupAndFirstAssignmentNanoseconds:
                endedAt - startedAt,
            laterOwnerComparisonAndReassignmentNanoseconds: 0,
            endedAt: endedAt
        )
    }

    private func applyAttributedExistingStorageOwnership(
        _ identity: StorageIdentity,
        current: NodeID,
        candidate: NodeID,
        pending: inout PendingAddition
    ) -> Bool {
        let candidateIndex = Int(candidate.rawValue)

        // Keep this developer-only mirror in semantic lockstep with the
        // clock-free implementation below.
        if nodes[candidateIndex].kind.isContainer {
            nodes[candidateIndex].contributedBytes = 0
            nodes[candidateIndex].aggregateBytes = 0
            nodes[candidateIndex].flags.insert([
                .storageReference,
                .repeatedDirectory,
            ])
            return false
        }
        guard Self.pathPrecedes(candidate, current, nodes: nodes, names: names) else {
            nodes[candidateIndex].contributedBytes = 0
            nodes[candidateIndex].aggregateBytes = 0
            nodes[candidateIndex].flags.insert(.storageReference)
            return false
        }

        addPending(&pending)
        let currentIndex = Int(current.rawValue)
        let contribution = nodes[currentIndex].contributedBytes
        nodes[currentIndex].contributedBytes = 0
        nodes[currentIndex].flags.remove(.storageOwner)
        nodes[currentIndex].flags.insert(.storageReference)
        if nodes[currentIndex].kind.isContainer {
            nodes[currentIndex].flags.insert(.repeatedDirectory)
        }
        let (reducedAggregate, underflow) =
            nodes[currentIndex].aggregateBytes
            .subtractingReportingOverflow(contribution)
        if underflow {
            nodes[currentIndex].flags.insert(.arithmeticOverflow)
            nodes[currentIndex].reasons.insert(.arithmeticOverflow)
        } else {
            nodes[currentIndex].aggregateBytes = reducedAggregate
        }
        subtractFromAncestors(of: current, amount: contribution)

        nodes[candidateIndex].contributedBytes =
            nodes[candidateIndex].reportedBytes ?? 0
        nodes[candidateIndex].aggregateBytes =
            nodes[candidateIndex].contributedBytes
        nodes[candidateIndex].flags.insert(.storageOwner)
        nodes[candidateIndex].flags.remove(.storageReference)
        storageOwners[identity] = candidate
        storageOwnerWriteCount += 1
        return true
    }

    private func assignStorageOwnership(
        _ identity: StorageIdentity,
        toCandidate candidate: NodeID,
        pending: inout PendingAddition
    ) {
        let candidateIndex = Int(candidate.rawValue)
        guard let current = storageOwners[identity] else {
            storageOwners[identity] = candidate
            storageOwnerWriteCount += 1
            nodes[candidateIndex].flags.insert(.storageOwner)
            return
        }

        // Container ownership must never move after discovery: the current
        // owner may already be queued or enumerating, and moving ownership
        // would allow both namespace aliases to recurse. Leaf hard-link and
        // clone ownership can still move to the deterministic preferred path.
        if nodes[candidateIndex].kind.isContainer {
            nodes[candidateIndex].contributedBytes = 0
            nodes[candidateIndex].aggregateBytes = 0
            nodes[candidateIndex].flags.insert([.storageReference, .repeatedDirectory])
            return
        }

        if Self.pathPrecedes(candidate, current, nodes: nodes, names: names) {
            // The old owner's bytes leave its ancestors as they stand after
            // the entries before this one, so the batch's bytes so far go
            // first. The old owner may be one of them, still pending.
            addPending(&pending)
            let currentIndex = Int(current.rawValue)
            let contribution = nodes[currentIndex].contributedBytes
            nodes[currentIndex].contributedBytes = 0
            nodes[currentIndex].flags.remove(.storageOwner)
            nodes[currentIndex].flags.insert(.storageReference)
            if nodes[currentIndex].kind.isContainer {
                nodes[currentIndex].flags.insert(.repeatedDirectory)
            }
            let (reducedAggregate, underflow) = nodes[currentIndex].aggregateBytes
                .subtractingReportingOverflow(contribution)
            if underflow {
                nodes[currentIndex].flags.insert(.arithmeticOverflow)
                nodes[currentIndex].reasons.insert(.arithmeticOverflow)
            } else {
                nodes[currentIndex].aggregateBytes = reducedAggregate
            }
            subtractFromAncestors(of: current, amount: contribution)

            nodes[candidateIndex].contributedBytes = nodes[candidateIndex].reportedBytes ?? 0
            nodes[candidateIndex].aggregateBytes = nodes[candidateIndex].contributedBytes
            nodes[candidateIndex].flags.insert(.storageOwner)
            nodes[candidateIndex].flags.remove(.storageReference)
            storageOwners[identity] = candidate
            storageOwnerWriteCount += 1
        } else {
            nodes[candidateIndex].contributedBytes = 0
            nodes[candidateIndex].aggregateBytes = 0
            nodes[candidateIndex].flags.insert(.storageReference)
            if nodes[candidateIndex].kind.isContainer {
                nodes[candidateIndex].flags.insert(.repeatedDirectory)
            }
        }
    }

    private func path(to id: NodeID) -> [[UInt8]] {
        var components: [[UInt8]] = []
        var current: NodeID? = id
        while let nodeID = current {
            let node = nodes[Int(nodeID.rawValue)]
            components.append(Array(names.comparison(Int(node.name.rawValue))))
            current = node.parent
        }
        return components.reversed()
    }

    /// Whether `lhs`'s path from the root precedes `rhs`'s: by the first
    /// component whose comparison bytes differ, else the shorter path first.
    /// Walks the parents in place, building no paths.
    private static func pathPrecedes(
        _ lhs: NodeID,
        _ rhs: NodeID,
        nodes: [StoredNode],
        names: NameArena
    ) -> Bool {
        func depth(_ id: NodeID) -> Int {
            var depth = 0
            var current = nodes[Int(id.rawValue)].parent
            while let nodeID = current {
                depth += 1
                current = nodes[Int(nodeID.rawValue)].parent
            }
            return depth
        }
        let leftDepth = depth(lhs)
        let rightDepth = depth(rhs)
        var left = lhs
        var right = rhs
        for _ in 0 ..< max(0, leftDepth - rightDepth) { left = nodes[Int(left.rawValue)].parent! }
        for _ in 0 ..< max(0, rightDepth - leftDepth) { right = nodes[Int(right.rawValue)].parent! }
        // Level by level from the shorter path's depth up to the root: the
        // last pair that differs is the first difference from the root.
        // Above a shared node every component is shared.
        var differing: (left: NameID, right: NameID)?
        while left != right {
            let leftNode = nodes[Int(left.rawValue)]
            let rightNode = nodes[Int(right.rawValue)]
            if names.comparison(Int(leftNode.name.rawValue))
                != names.comparison(Int(rightNode.name.rawValue)) {
                differing = (leftNode.name, rightNode.name)
            }
            guard let leftParent = leftNode.parent,
                  let rightParent = rightNode.parent else { break }
            left = leftParent
            right = rightParent
        }
        guard let differing else { return leftDepth < rightDepth }
        return names.comparison(Int(differing.left.rawValue))
            .lexicographicallyPrecedes(names.comparison(Int(differing.right.rawValue)))
    }

    /// Adds the pending bytes to their parent and its ancestors in one walk.
    private func addPending(_ pending: inout PendingAddition) {
        guard pending.amount > 0 else { return }
        var current: NodeID? = pending.parent
        while let nodeID = current {
            let index = Int(nodeID.rawValue)
            let (sum, overflow) = nodes[index].aggregateBytes.addingReportingOverflow(pending.amount)
            if overflow || pending.overflowed {
                nodes[index].aggregateBytes = UInt64.max
                nodes[index].flags.insert(.arithmeticOverflow)
                nodes[index].reasons.insert(.arithmeticOverflow)
            } else {
                nodes[index].aggregateBytes = sum
            }
            current = nodes[index].parent
        }
        pending.amount = 0
        pending.overflowed = false
    }

    /// Sets a node's reported bytes to `bytes` and moves its own and its
    /// ancestors' totals by the difference; a storage reference contributes
    /// nothing, so only its reported bytes change. Returns whether anything
    /// changed; the caller advances the revision. A node whose bytes are
    /// unknown keeps them unknown, since its reason has reached its
    /// ancestors, and nothing changes once the scan is cancelling.
    private func setMeasuredBytes(_ bytes: UInt64, of id: NodeID) throws -> Bool {
        let index = try index(for: id)
        guard case .active = stateValue,
              let reported = nodes[index].reportedBytes, reported != bytes else { return false }
        nodes[index].reportedBytes = bytes
        guard !nodes[index].flags.contains(.storageReference) else { return true }
        let contributed = nodes[index].contributedBytes
        nodes[index].contributedBytes = bytes
        if bytes > contributed {
            var pending = PendingAddition(parent: id)
            pending.add(bytes - contributed)
            addPending(&pending)
        } else if bytes < contributed {
            let amount = contributed - bytes
            let (reduced, underflow) = nodes[index].aggregateBytes.subtractingReportingOverflow(amount)
            if underflow || nodes[index].flags.contains(.arithmeticOverflow) {
                nodes[index].flags.insert(.arithmeticOverflow)
                nodes[index].reasons.insert(.arithmeticOverflow)
            } else {
                nodes[index].aggregateBytes = reduced
            }
            subtractFromAncestors(of: id, amount: amount)
        }
        return true
    }

    private func subtractFromAncestors(of id: NodeID, amount: UInt64) {
        guard amount > 0 else { return }
        var current = nodes[Int(id.rawValue)].parent
        while let nodeID = current {
            let index = Int(nodeID.rawValue)
            let (difference, underflow) = nodes[index].aggregateBytes.subtractingReportingOverflow(amount)
            if underflow || nodes[index].flags.contains(.arithmeticOverflow) {
                nodes[index].flags.insert(.arithmeticOverflow)
                nodes[index].reasons.insert(.arithmeticOverflow)
            } else {
                nodes[index].aggregateBytes = difference
            }
            current = nodes[index].parent
        }
    }

    private func propagateReasons(from id: NodeID, reasons: IncompletenessReasons) {
        var current: NodeID? = id
        while let nodeID = current {
            let index = Int(nodeID.rawValue)
            nodes[index].reasons.formUnion(reasons)
            current = nodes[index].parent
        }
    }

    private func makeRecord(id: NodeID, node: StoredNode) -> NodeRecord {
        let completeness: AggregateCompleteness
        if node.lifecycle != .complete {
            completeness = .discovering
        } else if node.reasons.isEmpty {
            completeness = .complete
        } else {
            completeness = .incomplete(
                knownBytes: node.aggregateBytes,
                reasonSummary: node.reasons
            )
        }
        return NodeRecord(
            id: id,
            parent: node.parent,
            name: node.name,
            kind: node.kind,
            reportedBytes: node.reportedBytes,
            contributedBytes: node.contributedBytes,
            aggregateBytes: node.aggregateBytes,
            completeness: completeness,
            lifecycle: node.lifecycle,
            flags: node.flags,
            // Resolved on export, so an owner change rewrites no member.
            storageOwner: node.storageIdentity.flatMap { storageOwners[$0] }
        )
    }

    // MARK: - Folder rescan

    /// An ended scan's tree, sharing the store's storage.
    struct Contents: Sendable {
        fileprivate let scanID: ScanID
        fileprivate let revision: Revision
        fileprivate let state: CoreScanState
        fileprivate let nodes: [StoredNode]
        fileprivate let names: NameArena
        fileprivate let nameIndex: NameIndex
        fileprivate let storageOwners: [StorageIdentity: NodeID]
        fileprivate let inspectionIdentities: [AdapterInspectionIdentity?]
        fileprivate let issues: [NodeID: [EntryIssue]]
        fileprivate let followedTargets: [NodeID: StorageIdentity]
        fileprivate let removedCount: Int
    }

    func contents() -> Contents {
        Contents(scanID: scanID, revision: revisionValue, state: stateValue, nodes: nodes, names: names,
                 nameIndex: nameIndex, storageOwners: storageOwners, inspectionIdentities: inspectionIdentities,
                 issues: issues, followedTargets: followedTargets, removedCount: removedCount)
    }

    /// `earlier`, an ended scan's tree, with what `rescan` found in `folder`
    /// in place of the folder's contents. An entry found again at its path
    /// with its kind keeps its ID, a new one gets an ID never used before.
    /// Storage ownership, totals and incompleteness are settled over the whole
    /// tree, as a new scan of it would settle them. A stale tree comes back
    /// completed, for the caller to judge.
    /// simplified: a removed entry leaves its slot (one `StoredNode`) and its
    /// name behind until the next full scan; compact the arena, keeping an ID
    /// table, if repeated rescans of a folder with much turnover matter.
    init(merging rescan: Contents, into earlier: Contents, at folder: NodeID) throws {
        let folderIndex = Int(folder.rawValue)
        let base = earlier.nodes.count
        scanID = earlier.scanID
        // An ended store's revision advances at most once more, going stale.
        revisionValue = Revision(rawValue: earlier.revision.rawValue + 2)
        stateValue = earlier.state == .stale ? .completed : earlier.state

        // The folder's earlier entries, by parent and name. A parent's index
        // is below its children's throughout, here and in the merged arena.
        func place(_ parent: UInt32, _ name: NameID) -> UInt64 { UInt64(parent) << 32 | UInt64(name.rawValue) }
        var inside = [Bool](repeating: false, count: base)
        var earlierByPlace: [UInt64: UInt32] = [:]
        for index in (folderIndex + 1) ..< max(base, folderIndex + 1) {
            guard let parent = earlier.nodes[index].parent,
                  parent == folder || inside[Int(parent.rawValue)] else { continue }
            inside[index] = true
            let key = place(parent.rawValue, earlier.nodes[index].name)
            if earlierByPlace[key] == nil { earlierByPlace[key] = UInt32(index) }
        }

        // A folder read outside, itself or through a followed link, is not
        // read again inside, as one scan of the tree reads it once.
        var followedOutside: Set<StorageIdentity> = []
        for (id, target) in earlier.followedTargets
        where !inside[Int(id.rawValue)] && !earlier.nodes[Int(id.rawValue)].flags.contains(.repeatedDirectory) {
            followedOutside.insert(target)
        }
        func isReadOutside(_ identity: StorageIdentity) -> Bool {
            if followedOutside.contains(identity) { return true }
            guard let owner = earlier.storageOwners[identity], owner != folder, !inside[Int(owner.rawValue)] else {
                return false
            }
            let node = earlier.nodes[Int(owner.rawValue)]
            return node.kind.isContainer && node.flags.isDisjoint(with: [.repeatedDirectory, .mountBoundary])
        }

        // Where each rescanned entry goes.
        let absent = UInt32.max
        var mergedNames = earlier.names
        var mergedNameIndex = earlier.nameIndex
        var nameIDs = [NameID?](repeating: nil, count: rescan.names.count)
        var placed = [UInt32](repeating: absent, count: rescan.nodes.count)
        var closed: Set<Int> = []
        var kept = [Bool](repeating: false, count: base)
        var next = base
        for index in rescan.nodes.indices {
            let node = rescan.nodes[index]
            if let parent = node.parent {
                let parentID = placed[Int(parent.rawValue)]
                if parentID == absent || (!closed.isEmpty && closed.contains(Int(parent.rawValue))) { continue }
                let nameIndex = Int(node.name.rawValue)
                let name = try nameIDs[nameIndex] ?? Self.intern(
                    DiscoveredName(packed: rescan.names.bytes, span: rescan.names.spans[nameIndex]),
                    names: &mergedNames, index: &mergedNameIndex)
                nameIDs[nameIndex] = name
                if let old = earlierByPlace.removeValue(forKey: place(parentID, name)),
                   earlier.nodes[Int(old)].kind == node.kind {
                    placed[index] = old
                    kept[Int(old)] = true
                } else {
                    guard next < Int(UInt32.max) else { throw TreeStoreError.capacityExceeded }
                    placed[index] = UInt32(next)
                    next += 1
                }
            } else {
                placed[index] = folder.rawValue
            }
            if node.kind.isContainer || node.flags.contains(.followedSymbolicLink),
               !node.flags.contains(.repeatedDirectory),
               let target = rescan.followedTargets[NodeID(rawValue: UInt32(index))] ?? node.storageIdentity,
               isReadOutside(target) {
                closed.insert(index)
            }
        }

        // The merged arena, at its exact size.
        var merged: [StoredNode] = []
        merged.reserveCapacity(next)
        merged.append(contentsOf: earlier.nodes)
        var identities: [AdapterInspectionIdentity?] = []
        identities.reserveCapacity(next)
        identities.append(contentsOf: earlier.inspectionIdentities)
        var removed = earlier.removedCount
        for index in inside.indices where inside[index] {
            merged[index].firstChild = nil
            guard !kept[index] else { continue }
            merged[index] = StoredNode(
                parent: nil, firstChild: nil, nextSibling: nil, name: merged[index].name, kind: .other,
                reportedBytes: nil, contributedBytes: 0, aggregateBytes: 0, lifecycle: .complete,
                flags: [], reasons: [], ownReasons: [], storageIdentity: nil)
            identities[index] = nil
            removed += 1
        }
        merged[folderIndex].firstChild = nil
        for index in rescan.nodes.indices where placed[index] != absent {
            var node = rescan.nodes[index]
            let id = Int(placed[index])
            if closed.contains(index) { node.flags.insert(.repeatedDirectory) }
            node.firstChild = nil
            if let parent = node.parent {
                let parentID = placed[Int(parent.rawValue)]
                node.parent = NodeID(rawValue: parentID)
                node.name = nameIDs[Int(node.name.rawValue)]!
                node.nextSibling = merged[Int(parentID)].firstChild
                merged[Int(parentID)].firstChild = NodeID(rawValue: UInt32(id))
            } else {
                // The folder keeps its place and name among its siblings.
                node.parent = merged[id].parent
                node.name = merged[id].name
                node.nextSibling = merged[id].nextSibling
            }
            if id < merged.count {
                merged[id] = node
                identities[id] = rescan.inspectionIdentities[index]
            } else {
                merged.append(node)
                identities.append(rescan.inspectionIdentities[index])
            }
        }
        func isRescanned(_ index: Int) -> Bool { index >= base || index == folderIndex || inside[index] }
        func moved<Value>(_ old: [NodeID: Value], _ new: [NodeID: Value]) -> [NodeID: Value] {
            var result = old.filter { !isRescanned(Int($0.key.rawValue)) }
            for (id, value) in new where placed[Int(id.rawValue)] != absent {
                result[NodeID(rawValue: placed[Int(id.rawValue)])] = value
            }
            return result
        }
        let mergedIssues = moved(earlier.issues, rescan.issues)
        let targets = moved(earlier.followedTargets, rescan.followedTargets)

        // A file with links on both sides: an entry read while the file had
        // one link carries no storage identity, and the rescan measured the
        // file last. The file's own identity tells that both are one.
        var sharedOutside: [AdapterInspectionIdentity: StorageIdentity] = [:]
        for index in merged.indices where !merged[index].kind.isContainer && !isRescanned(index) {
            if let storage = merged[index].storageIdentity, let file = identities[index] { sharedOutside[file] = storage }
        }
        var sharedInside: [AdapterInspectionIdentity: (storage: StorageIdentity, bytes: UInt64)] = [:]
        for index in merged.indices where !merged[index].kind.isContainer && isRescanned(index) {
            guard let file = identities[index] else { continue }
            if merged[index].storageIdentity == nil { merged[index].storageIdentity = sharedOutside[file] }
            if let storage = merged[index].storageIdentity, let bytes = merged[index].reportedBytes {
                sharedInside[file] = (storage, bytes)
            }
        }
        if !sharedInside.isEmpty {
            for index in merged.indices where !merged[index].kind.isContainer && !isRescanned(index) {
                guard let file = identities[index], let shared = sharedInside[file],
                      merged[index].reportedBytes != nil else { continue }
                merged[index].storageIdentity = shared.storage
                merged[index].reportedBytes = shared.bytes
            }
        }

        // Ownership by the import's rules, unread folders last, so that a
        // folder that was read owns its storage.
        var owners: [StorageIdentity: NodeID] = [:]
        owners.reserveCapacity(earlier.storageOwners.count)
        func claim(_ index: Int, _ identity: StorageIdentity) {
            let candidate = NodeID(rawValue: UInt32(index))
            if let current = owners[identity] {
                guard !merged[index].kind.isContainer,
                      Self.pathPrecedes(candidate, current, nodes: merged, names: mergedNames) else {
                    merged[index].contributedBytes = 0
                    merged[index].flags.insert(.storageReference)
                    if merged[index].kind.isContainer { merged[index].flags.insert(.repeatedDirectory) }
                    return
                }
                merged[Int(current.rawValue)].contributedBytes = 0
                merged[Int(current.rawValue)].flags.remove(.storageOwner)
                merged[Int(current.rawValue)].flags.insert(.storageReference)
            }
            owners[identity] = candidate
            merged[index].flags.insert(.storageOwner)
        }
        var repeated: [Int] = []
        for index in merged.indices {
            merged[index].contributedBytes = merged[index].reportedBytes ?? 0
            merged[index].flags.subtract([.storageOwner, .storageReference])
            if merged[index].flags.contains(.repeatedDirectory) { repeated.append(index) }
            guard let identity = merged[index].storageIdentity,
                  !merged[index].kind.isContainer || !merged[index].flags.contains(.repeatedDirectory) else { continue }
            claim(index, identity)
        }
        // A folder whose contents were counted elsewhere, where they no
        // longer are, was never read: it is incomplete until it is.
        var followed: Set<StorageIdentity> = []
        for (id, target) in targets where !merged[Int(id.rawValue)].flags.contains(.repeatedDirectory) {
            followed.insert(target)
        }
        let unread = repeated.filter { index in
            guard merged[index].firstChild == nil,
                  let target = targets[NodeID(rawValue: UInt32(index))] ?? merged[index].storageIdentity else {
                return false
            }
            guard let owner = owners[target], merged[Int(owner.rawValue)].kind.isContainer else {
                return !followed.contains(target)
            }
            return false
        }
        for index in repeated {
            if merged[index].ownReasons == .unknownDescendants,
               mergedIssues[NodeID(rawValue: UInt32(index))] == nil { merged[index].ownReasons = [] }
            if merged[index].kind.isContainer, let identity = merged[index].storageIdentity { claim(index, identity) }
        }
        for index in unread { merged[index].ownReasons.insert(.unknownDescendants) }

        // Totals and incompleteness, children before their parents. A
        // cancelled scan marked each folder it left unfinished itself.
        for index in merged.indices {
            merged[index].aggregateBytes = merged[index].contributedBytes
            merged[index].reasons = merged[index].ownReasons
            if !merged[index].ownReasons.contains(.arithmeticOverflow) {
                merged[index].flags.remove(.arithmeticOverflow)
            }
        }
        for index in stride(from: merged.count - 1, through: 1, by: -1) {
            guard let parent = merged[index].parent else { continue }
            let parentIndex = Int(parent.rawValue)
            let (sum, overflow) = merged[parentIndex].aggregateBytes
                .addingReportingOverflow(merged[index].aggregateBytes)
            merged[parentIndex].aggregateBytes = overflow ? .max : sum
            if overflow {
                merged[parentIndex].flags.insert(.arithmeticOverflow)
                merged[parentIndex].reasons.insert(.arithmeticOverflow)
            }
            let passed = merged[index].reasons.subtracting(.cancelled)
            if !passed.isEmpty { merged[parentIndex].reasons.formUnion(passed.union(.unknownDescendants)) }
        }

        nodes = merged
        names = mergedNames
        nameIndex = mergedNameIndex
        storageOwners = owners
        inspectionIdentities = identities
        issues = mergedIssues
        followedTargets = targets
        removedCount = removed
    }

    /// The folder's path from the root, in comparison bytes; throws unless
    /// `id` names a folder below the root.
    func folderPath(_ id: NodeID) throws -> [[UInt8]] {
        guard id != rootID, try nodes[index(for: id)].kind.isContainer else {
            throw TreeStoreError.parentIsNotContainer(id)
        }
        return Array(path(to: id).dropFirst())
    }

    func setUnaccountedSpace(_ value: UnaccountedSpaceRecord?) { unaccountedSpaceValue = value }

    /// The size of each of `ids` that names an entry.
    func sizes(of ids: Set<NodeID>) -> [NodeID: UInt64] {
        var result: [NodeID: UInt64] = [:]
        for id in ids where isPresent(id) { result[id] = nodes[Int(id.rawValue)].aggregateBytes }
        return result
    }

    func overview(staleCause: SnapshotStaleCause?) throws -> ScanOverview {
        var containers: UInt64 = 0
        for node in nodes where isTraversalContainer(node)
            && node.flags.isDisjoint(with: [.repeatedDirectory, .mountBoundary]) { containers += 1 }
        var counts: [ScanIssueCategory: UInt64] = [:]
        var warnings: Set<EntryIssue> = []
        for issue in issues.values.joined() {
            counts[issue.category, default: 0] += 1
            warnings.insert(issue)
        }
        return ScanOverview(
            summary: try summary(),
            staleCause: stateValue == .stale ? staleCause : nil,
            progress: ScanProgress(
                discoveredNodes: UInt64(count),
                completedContainers: containers,
                pendingContainers: 0,
                knownBytes: nodes[0].aggregateBytes,
                issueCount: counts.values.reduce(0, +),
                issueCounts: ScanIssueCategory.allCases.compactMap { category in
                    counts[category].map { ScanIssueCount(category: category, count: $0) }
                }
            ),
            warnings: Array(warnings)
        )
    }

    private func advanceRevision() {
        let (next, overflow) = revisionValue.rawValue.addingReportingOverflow(1)
        precondition(!overflow, "revision space exhausted")
        revisionValue = Revision(rawValue: next)
    }
}

/// A page's rows, best first, kept in order as candidates arrive, at most
/// `capacity` of them; tree pages and presentation lists rank through it.
/// Once the page is full, a candidate is first tested against
/// the last row; its place is then searched from where the previous one
/// went in (that gap, then a binary search of the side it falls on). So
/// candidates arriving in order or in reverse order, as siblings of equal
/// size do (the sibling chain runs newest first, ties break oldest first),
/// take one or two comparisons each, and the rows need no ordering
/// afterwards. The rows sit in a ring, so a row going in at either end
/// moves no other.
/// simplified: a row going in between moves the nearer part of the ring, up
/// to half the page, so input whose rows keep landing mid-page moves up to
/// n·k/2 rows where a bounded heap moves about n·log2 k; rank those in a
/// heap if that comes to matter.
private struct PageRanking<Element>: RandomAccessCollection {
    private var ring: [Element] = []
    private var first = 0
    private var capacity = 0
    private var lastPlace = 0
    private(set) var count = 0
    /// Rows written into the ring so far, each candidate kept and each row
    /// moved over for it; tests read them and their bytes.
    private(set) var movedRows = 0
    var movedBytes: Int { movedRows * MemoryLayout<Element>.stride }

    var startIndex: Int { 0 }
    var endIndex: Int { count }
    subscript(position: Int) -> Element { ring[(first + position) % capacity] }

    /// Empties the page for up to `capacity` rows, reusing the ring;
    /// `filler` only fills slots no row has reached yet.
    mutating func reset(capacity: Int, filler: Element) {
        self.capacity = Swift.max(capacity, 0)
        if ring.count < self.capacity {
            ring.append(contentsOf: repeatElement(filler, count: self.capacity - ring.count))
        }
        first = 0
        count = 0
        lastPlace = 0
    }

    /// Keeps `candidate` in its place if it is among the best `capacity`
    /// so far; `before` orders two candidates. Returns the candidate turned
    /// away, or the last row if it left the page for it.
    @discardableResult
    mutating func offer(_ candidate: Element, by before: (Element, Element) -> Bool) -> Element? {
        guard capacity > 0 else { return candidate }
        var lower = 0
        var upper = count
        if count == capacity {
            guard before(candidate, self[count - 1]) else { return candidate }
            upper = count - 1
        }
        let near = Swift.min(lastPlace, upper)
        if near > lower {
            if before(candidate, self[near - 1]) { upper = near - 1 } else { lower = near }
        }
        if near < upper {
            if before(candidate, self[near]) { upper = near } else { lower = near + 1 }
        }
        while lower < upper {
            let middle = (lower + upper) / 2
            if before(candidate, self[middle]) { upper = middle } else { lower = middle + 1 }
        }
        var leaving: Element?
        if count == capacity { // the last row leaves the page
            leaving = self[count - 1]
            count -= 1
        }
        movedRows += 1 + Swift.min(lower, count - lower)
        if lower < count - lower {
            first = (first + capacity - 1) % capacity
            for index in 0..<lower {
                ring[(first + index) % capacity] = ring[(first + index + 1) % capacity]
            }
        } else {
            for index in stride(from: count, to: lower, by: -1) {
                ring[(first + index) % capacity] = ring[(first + index - 1) % capacity]
            }
        }
        ring[(first + lower) % capacity] = candidate
        count += 1
        lastPlace = lower
        return leaving
    }
}
