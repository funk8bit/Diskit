/// Result-surface decisions shared by native clients. Counts describe the
/// scanned root and its hierarchy, never a filtered or paged File Type view.
public struct ScanResultPresentation: Sendable {
    public let successfulEmpty: Bool

    public static func showsFailureRecovery(phase: ProductScanPhase, hasVisibleResults: Bool) -> Bool {
        phase == .failed && !hasVisibleResults
    }

    public init(phase: ProductScanPhase, hasRevision: Bool, stale: Bool,
                rootComplete: Bool, issueCount: UInt64, discoveredNodes: UInt64,
                pendingContainers: UInt64, focusedOnRoot: Bool, hierarchyMemberCount: Int) {
        successfulEmpty = phase == .completed && hasRevision && !stale
            && rootComplete && issueCount == 0 && pendingContainers == 0
            && discoveredNodes == 1 && focusedOnRoot && hierarchyMemberCount == 0
    }
}
