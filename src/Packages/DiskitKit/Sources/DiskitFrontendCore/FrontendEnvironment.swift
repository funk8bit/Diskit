import DiskitLocalization
import DiskitProductCore
import DiskitScanner

/// Native capabilities are supplied by the Linux/Windows shell. Tests inject
/// roots into the real scanner; this module never selects a platform adapter.
package struct FrontendEnvironment: Sendable {
    package let scanRoot: @Sendable (String) throws -> ScanRootToken
    package var prepareMFT: (@Sendable (FrontendMFTOptions,
        @Sendable (FrontendPreparationUpdate) -> Void) throws -> FrontendPreparedScan)?
    package var validateMFTOptions: @Sendable (Bool, Bool) throws -> Void = { _, _ in }
    package var prepareGathered: (@Sendable (InspectionTarget, String) throws -> FrontendGatheredTarget)?
    package var inspectionPath: @Sendable (InspectionTarget, String, NodeID) throws -> String? = { _, _, _ in nil }
    package var pathSeparator = "/"
    package var supportsFileTypeGrouping = false
    package var presentationDepth = 4
    package var presentationFraction = SmallObjectAggregator.defaultFractionThreshold

    package init(scanRoot: @escaping @Sendable (String) throws -> ScanRootToken) {
        self.scanRoot = scanRoot
    }
}

/// An MFT scan was requested from an environment without that capability.
package struct FrontendMFTUnavailableError: Error, Equatable, CustomStringConvertible, ProductMessageError {
    package init() {}
    package var productMessage: ProductMessage { ProductMessage(.mft_unavailable) }
    package var description: String { productMessage.english }
}

/// A path the frontend passed as bytes that are not valid UTF-8. The scanner's
/// roots and the native actions take strings, so a repaired copy would name a
/// different file; the request is refused instead.
package struct FrontendUnrepresentablePathError: Error, Equatable, CustomStringConvertible, ProductMessageError {
    package init() {}
    package var productMessage: ProductMessage { ProductMessage(.operation_invalid_name) }
    package var description: String { productMessage.english }
}

package struct FrontendMFTOptions: Sendable {
    package let path: String
    package let maximumReadSize: Int
    package let reusesReadBuffer: Bool
    package let avoidsCommonAttributeCopy: Bool
    package let usesContiguousDisplayNameDecoding: Bool
    package let collectTreeStoreAttribution: Bool
    package let useSingleProbeNameInterning: Bool
    package let collectEdgeAttribution: Bool
    /// The root's raw UTF-16 units when the frontend passed them, which
    /// `path` (then a display copy) may not reproduce; nil means `path`'s.
    package var pathUTF16: [UInt16]? = nil
}

package enum FrontendPreparationUpdate: Sendable {
    case progress(parsedRecords: UInt64, logicalBytes: UInt64, totalBytes: UInt64, totalRecords: UInt64)
    case stage(phase: String, text: String)
}

/// Encode native performance diagnostics without importing their platform types
/// into the session. The wrapper preserves the native object's JSON fields.
package struct FrontendPerformance: Encodable, Sendable {
    private let encodeValue: @Sendable (any Encoder) throws -> Void
    private let project: @Sendable (Duration) -> FrontendPerformance
    package let presentationProjectionMilliseconds: UInt64

    package init<Value: Encodable & Sendable>(_ value: Value, presentationProjectionMilliseconds: UInt64,
                                             projecting: @escaping @Sendable (Duration) -> FrontendPerformance) {
        encodeValue = { try value.encode(to: $0) }
        self.presentationProjectionMilliseconds = presentationProjectionMilliseconds
        project = projecting
    }

    package func encode(to encoder: any Encoder) throws { try encodeValue(encoder) }
    package func projecting(_ duration: Duration) -> Self { project(duration) }
}

package struct FrontendPreparedScan: Sendable {
    package let root: ScanRootToken
    package let treeStoreAttribution: TreeStoreInsertionAttribution?
    package let performance: (@Sendable (Duration, ScanStageTimings, Duration) -> FrontendPerformance)?

    package init(root: ScanRootToken, treeStoreAttribution: TreeStoreInsertionAttribution? = nil,
                 performance: (@Sendable (Duration, ScanStageTimings, Duration) -> FrontendPerformance)? = nil) {
        self.root = root
        self.treeStoreAttribution = treeStoreAttribution
        self.performance = performance
    }
}

/// The native closure captures the retained identity and performs final-boundary
/// revalidation. The shared session still owns run/decision/cancellation policy.
package struct FrontendGatheredTarget: Sendable {
    package typealias Decide = @Sendable (GatheredPromptKind, String, Bool, Bool) async throws -> GatheredDecision
    package let perform: @Sendable (GatheredAction, String?, Decide) async throws -> Void

    package init(perform: @escaping @Sendable (GatheredAction, String?, Decide) async throws -> Void) {
        self.perform = perform
    }
}

package enum FrontendItemCommands {
    package static func kind(_ value: String?) -> NodeKind? {
        switch value {
        case "file": .regularFile
        case "directory": .directory
        case "package": .packageDirectory
        case "link": .symbolicLink
        case "other": .other
        default: nil
        }
    }
}
