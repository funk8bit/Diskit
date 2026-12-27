import DiskitScanner
import DiskitLocalization

public struct FileTypeScope: Hashable, Sendable {
    public let scan: ScanID
    public let root: NodeID
    public let revision: Revision
    public let representedNodes: [NodeID]
    public let requiresIndex: Bool
    public init(scan: ScanID, root: NodeID, revision: Revision,
                representedNodes: [NodeID], requiresIndex: Bool) {
        self.scan = scan; self.root = root; self.revision = revision
        self.representedNodes = Array(Set(representedNodes)).sorted()
        self.requiresIndex = requiresIndex
    }
}
public struct FileTypeRequest: Hashable, Sendable {
    public let scope: FileTypeScope
    public let generation: UInt64
}

/// One current scope, one lazy request and one coherent result. Native adapters
/// execute queries; this state owns cache eligibility, failure/retry, selection,
/// paging and acceptance of asynchronous responses.
public struct FileTypeState: Sendable {
    public enum Phase: String, Sendable { case inactive, unavailable, computing, ready, empty, failed }
    public private(set) var enabled = false
    public private(set) var phase: Phase = .inactive
    public private(set) var scope: FileTypeScope?
    public private(set) var histogram: FileTypeHistogram?
    public private(set) var index: FileTypeIndex?
    public private(set) var error: ProductMessage?
    public private(set) var selectedType = ""
    public private(set) var page = 0
    private var eligible = false
    public private(set) var generation: UInt64 = 0
    /// Advances with every change of the state, and not for a call that
    /// changes nothing; `invalidateScope` always advances it.
    public private(set) var version: UInt64 = 0
    public private(set) var workspaceEnabled = false
    public private(set) var emphasizedType: String?
    private var request: FileTypeRequest?
    public init() {}

    public mutating func setWorkspaceEnabled(_ enabled: Bool) {
        guard workspaceEnabled != enabled else { return }
        workspaceEnabled = enabled; generation &+= 1; version &+= 1
        request = nil
        if phase == .computing { phase = eligible ? .inactive : .unavailable }
        if enabled && phase == .failed { retry() }
    }
    /// Canonical summary keys only. nil clears; a repeated choice retains emphasis.
    @discardableResult public mutating func emphasize(type: String?, generation: UInt64) -> Bool {
        guard workspaceEnabled, generation == self.generation,
              type == nil || histogram?.rows.contains(where: { $0.type == type }) == true else { return false }
        if emphasizedType != type { emphasizedType = type; version &+= 1 }
        return true
    }
    public mutating func setEnabled(_ enabled: Bool, generation expected: UInt64? = nil) {
        guard expected == nil || expected == generation, enabled != self.enabled else { return }
        version &+= 1
        self.enabled = enabled
        if enabled && phase == .failed { retry() }
    }
    public mutating func reset() {
        enabled = false; invalidateScope()
    }
    public mutating func invalidateScope() {
        generation &+= 1; version &+= 1; emphasizedType = nil; scope = nil; request = nil; eligible = false
        histogram = nil; index = nil; error = nil; phase = .inactive
        selectedType = ""; page = 0
    }
    public mutating func synchronize(_ scope: FileTypeScope, scanState: CoreScanState) {
        let allowed = scanState == .completed || scanState == .stale
        if self.scope != scope || eligible != allowed {
            let sameRoot = self.scope?.scan == scope.scan && self.scope?.root == scope.root
            generation &+= 1; version &+= 1; request = nil; histogram = nil; index = nil; error = nil
            self.scope = scope; eligible = allowed
            phase = allowed ? .inactive : .unavailable
            if !sameRoot { selectedType = ""; page = 0; emphasizedType = nil }
        }
    }
    public mutating func retry() {
        guard phase == .failed else { return }
        generation &+= 1; version &+= 1; request = nil; error = nil
        phase = eligible ? .inactive : .unavailable
    }
    public mutating func takeRequest() -> FileTypeRequest? {
        guard (enabled || workspaceEnabled), eligible, phase == .inactive, let scope else { return nil }
        let value = FileTypeRequest(scope: scope, generation: generation)
        request = value; phase = .computing; version &+= 1
        return value
    }
    public func accepts(_ value: FileTypeRequest) -> Bool { request == value && scope == value.scope }
    @discardableResult public mutating func complete(_ value: FileTypeRequest,
        histogram: FileTypeHistogram, index: FileTypeIndex?) -> Bool {
        guard accepts(value) else { return false }
        let scope = value.scope
        let validHistogram = histogram.scan == scope.scan && histogram.root == scope.root && histogram.revision == scope.revision
        let validSummary = histogram.summary.map { summary in
            summary.rows.map { FileTypeRow(type: $0.type, allocatedBytes: $0.bytes) } == histogram.rows
                && histogram.regionSummaries.map(\.node).sorted() == scope.representedNodes
                && (index.map { $0.groups.map { FileTypeTotal(type: $0.type, bytes: $0.bytes, count: UInt64($0.count)) } == summary.rows } ?? true)
        } ?? !workspaceEnabled
        let validIndex = index.map {
            $0.scan == scope.scan && $0.root == scope.root && $0.revision == scope.revision
                && $0.totalBytes == histogram.totalAllocatedBytes
                && $0.groups.map { FileTypeRow(type: $0.type, allocatedBytes: $0.bytes) } == histogram.rows
        } ?? !scope.requiresIndex
        guard validHistogram, validSummary, validIndex else {
            return fail(value, message: ProductMessage(.file_type_failed_detail,
                messages: ["detail": QueryError.querySnapshotExpired.productMessage]))
        }
        version &+= 1
        if !histogram.rows.contains(where: { $0.type == emphasizedType }) { emphasizedType = nil }
        request = nil; self.histogram = histogram; self.index = index; error = nil
        phase = histogram.rows.isEmpty ? .empty : .ready
        normalizeSelection()
        return true
    }
    @discardableResult public mutating func fail(_ value: FileTypeRequest, message: ProductMessage) -> Bool {
        guard accepts(value) else { return false }
        version &+= 1
        request = nil; histogram = nil; index = nil; error = message; phase = .failed
        return true
    }
    @discardableResult public mutating func select(type: String, page: Int, generation expected: UInt64? = nil) -> Bool {
        guard expected == nil || expected == generation else { return false }
        guard enabled, histogram != nil else { return false }
        let previous = (selectedType, self.page)
        selectedType = type; self.page = max(0, page); normalizeSelection()
        if (selectedType, self.page) != previous { version &+= 1 }
        return true
    }
    /// The summary-only Results view uses repeat-click selection without
    /// requesting a member index or changing the hierarchy graph.
    @discardableResult public mutating func toggleSelection(type: String, generation expected: UInt64? = nil) -> Bool {
        guard phase == .ready, histogram?.rows.contains(where: { $0.type == type }) == true else { return false }
        return select(type: selectedType == type ? "" : type, page: 0, generation: expected)
    }
    private mutating func normalizeSelection() {
        guard !selectedType.isEmpty, histogram?.rows.contains(where: { $0.type == selectedType }) == true else {
            selectedType = ""; page = 0; return
        }
        let count = index?.groups.first(where: { $0.type == selectedType })?.count ?? 0
        let pages = max(1, (max(1, count) - 1) / FileTypeGraphPage.pageSize + 1)
        page = min(page, pages - 1)
    }
    public var graph: FileTypeGraphPage? {
        guard enabled, let index else { return nil }
        return FileTypeGraphPage.make(index: index, selectedType: selectedType, page: page)
    }
    public func groupTarget(_ id: UInt32) -> String? { graph?.groupTarget(id) }
}
