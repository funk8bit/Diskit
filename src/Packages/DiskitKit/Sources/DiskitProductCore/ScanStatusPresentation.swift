import DiskitLocalization

/// Common result guidance. Native clients own styling and disclosure controls.
public struct ScanStatusPresentation: Sendable {
    public let title: ProductMessage
    public let guidance: ProductMessage

    /// `errorDetail`, the failure as a keyed message, is preferred over `error`,
    /// its diagnostic description. A phase other than `failed` has one after a
    /// failed rescan of a folder, whose earlier results it still describes.
    public init(phase: ProductScanPhase, hasRevision: Bool, issueCount: UInt64, error: String? = nil,
                errorDetail: ProductMessage? = nil) {
        let failure = errorDetail.map { ProductMessage(.scan_failed_detail, messages: ["detail": $0]) }
            ?? error.flatMap { $0.isEmpty ? nil : ProductMessage(.scan_failed_detail, arguments: ["detail": $0]) }
        // A cancelled scan says it was cancelled, issues or not.
        if issueCount > 0 && phase == .completed {
            title = ProductMessage(.status_access_limited)
            guidance = failure ?? ProductMessage(.guidance_access_limited)
            return
        }
        switch phase {
        case .idle:
            title = ProductMessage(.status_ready)
            guidance = ProductMessage(.guidance_complete)
        case .scanning:
            title = ProductMessage(hasRevision ? .status_progressive : .status_starting)
            guidance = ProductMessage(.guidance_scanning)
        case .cancelling:
            title = ProductMessage(.status_cancelling)
            guidance = ProductMessage(.guidance_cancelling)
        case .completed:
            title = ProductMessage(.status_complete)
            guidance = failure ?? ProductMessage(.guidance_complete)
        case .stale:
            title = ProductMessage(.status_stale)
            guidance = failure ?? ProductMessage(.guidance_stale)
        case .cancelled:
            title = ProductMessage(.status_cancelled)
            guidance = failure ?? ProductMessage(.guidance_cancelled)
        case .failed:
            title = ProductMessage(.status_failed)
            guidance = failure ?? ProductMessage(.guidance_failed)
        }
    }
}
