import DiskitLocalization
import DiskitScanner

/// What changed after a completed result was presented, for the stale line.
public extension SnapshotStaleCause {
    /// The whole stale status line: "Snapshot stale — <cause>".
    var statusLine: ProductMessage {
        ProductMessage(.status_stale_cause, messages: ["cause": message])
    }

    var message: ProductMessage {
        switch self {
        case let .sizeChanged(path):
            ProductMessage(.stale_cause_size_changed, arguments: ["path": path])
        case let .uncertainChange(path, uncertainty):
            ProductMessage(uncertainty.messageKey, arguments: ["path": path])
        case let .rootChanged(path):
            ProductMessage(.stale_cause_root_changed, arguments: ["path": path])
        case .unlocatedChange(.overflow):
            ProductMessage(.stale_cause_overflow)
        case .unlocatedChange(.watchFailed):
            ProductMessage(.stale_cause_watch_failed)
        case .unlocatedChange(.unspecified):
            ProductMessage(.stale_cause_unspecified)
        case .trackingLimit:
            ProductMessage(.stale_cause_tracking_limit)
        case .filesystemOperation:
            ProductMessage(.stale_cause_filesystem_operation)
        }
    }
}

private extension SnapshotChangeUncertainty {
    var messageKey: ProductMessageKey {
        switch self {
        case .renamed: .stale_cause_renamed
        case .restatFailed: .stale_cause_restat_failed
        case .kindChanged: .stale_cause_kind_changed
        case .sharedStorage: .stale_cause_shared_storage
        case .incompleteEntry: .stale_cause_incomplete_entry
        case .unwatchedDirectory: .stale_cause_unwatched_directory
        }
    }
}
