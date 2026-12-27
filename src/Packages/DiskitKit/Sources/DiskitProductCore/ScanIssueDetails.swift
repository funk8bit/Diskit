import DiskitScanner

/// Terminal diagnostic details, independent of category counts and native OS wording.
public struct ScanIssueDetails: Equatable, Sendable {
    public let recoverableIOCodes: [Int32]

    public init(warnings: [EntryIssue] = []) {
        recoverableIOCodes = Set(warnings.compactMap { issue -> Int32? in
            if case let .recoverableIO(code) = issue { return code }
            return nil
        }).sorted()
    }

    /// Progressive counts do not contain codes. Retain terminal details through
    /// invalidation; only a new scan or a new terminal payload replaces them.
    public mutating func consume(_ event: ScanEvent) {
        switch event {
        case .started: self = Self()
        case let .finished(value): self = Self(warnings: value.warnings)
        case let .cancelled(value): self = Self(warnings: value.warnings)
        case let .failed(value): self = Self(warnings: value.warnings)
        case .changed, .snapshotInvalidated: break
        }
    }
}
