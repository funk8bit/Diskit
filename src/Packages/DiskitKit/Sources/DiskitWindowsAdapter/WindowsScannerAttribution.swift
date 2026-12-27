import Foundation

package enum WindowsStreamBufferStrategy: String, Sendable {
    case freshPerEntry
    case directoryScratch
}

package enum WindowsMetadataPipelineStrategy: Sendable, Equatable {
    case serial
    case bounded(width: Int)

    package var label: String {
        switch self {
        case .serial:
            "serial"
        case .bounded:
            "bounded"
        }
    }

    package var boundedWidth: Int? {
        switch self {
        case .serial:
            nil
        case let .bounded(width):
            max(2, min(width, 8))
        }
    }
}

package enum WindowsMediaClassificationStrategy: Sendable {
    case automatic
    case localUnknownControl

    package var label: String {
        switch self {
        case .automatic:
            "automatic"
        case .localUnknownControl:
            "localUnknownControl"
        }
    }
}

final class WindowsStreamBufferScratch: @unchecked Sendable {
    var buffer = [UInt8](repeating: 0, count: 4_096)
    var useCount: UInt64 = 0
}

package struct WindowsScannerAttributionSnapshot: Sendable {
    package var rootCount: UInt64 = 0
    package var solidStateRootCount: UInt64 = 0
    package var unknownMediaRootCount: UInt64 = 0
    package var directoryCount: UInt64 = 0
    package var parsedRecordCount: UInt64 = 0
    package var processedEntryCount: UInt64 = 0
    package var constructedEntryCount: UInt64 = 0
    package var metadataOpenSkippedCount: UInt64 = 0
    package var entryMetadataFailureCount: UInt64 = 0
    package var metadataPipelineDirectoryCount: UInt64 = 0
    package var metadataPipelineEntryCount: UInt64 = 0
    package var metadataPipelineWorkerCount: UInt64 = 0
    package var metadataPipelineMaximumWidth: UInt64 = 0

    package var directoryQueryCallCount: UInt64 = 0
    package var legacyDirectoryQueryCount: UInt64 = 0
    package var directoryQuerySuccessCount: UInt64 = 0
    package var directoryQueryEndCount: UInt64 = 0
    package var directoryQueryFailureCount: UInt64 = 0
    package var directoryQueryBufferBytes: UInt64 = 0
    package var directoryBufferAllocationCount: UInt64 = 0
    package var directoryParsedBytes: UInt64 = 0
    package var maximumDirectoryParsedBytes: UInt64 = 0
    package var directoryParseFailureCount: UInt64 = 0

    package var relativeOpenCallCount: UInt64 = 0
    package var relativeOpenSuccessCount: UInt64 = 0
    package var relativeOpenFailureCount: UInt64 = 0
    package var entryRelativeOpenCallCount: UInt64 = 0
    package var reparseFollowOpenCallCount: UInt64 = 0
    /// A folder's own open for its listing, from its parent, after its
    /// discovery; `folderReopenNanoseconds` times these opens.
    package var folderReopenCallCount: UInt64 = 0

    package var identityQueryCallCount: UInt64 = 0
    package var identityQuerySuccessCount: UInt64 = 0
    package var identityQueryFailureCount: UInt64 = 0
    package var legacyIdentityQueryCount: UInt64 = 0
    /// An NTFS folder's reopen queried for its ID and allocation in one
    /// call, in place of its identity query.
    package var folderMeasureQueryCallCount: UInt64 = 0
    package var folderMeasureQuerySuccessCount: UInt64 = 0
    package var folderMeasureQueryFailureCount: UInt64 = 0
    package var standardQueryCallCount: UInt64 = 0
    package var standardQuerySuccessCount: UInt64 = 0
    package var standardQueryFailureCount: UInt64 = 0
    package var statQueryCallCount: UInt64 = 0
    package var statQuerySuccessCount: UInt64 = 0
    package var statQueryFailureCount: UInt64 = 0
    package var byNameQueryCallCount: UInt64 = 0
    package var byNameQuerySuccessCount: UInt64 = 0
    package var byNameQueryFailureCount: UInt64 = 0
    /// NTFS entries opened to be measured: the by-name query failed, or the
    /// entry is a reparse point or has a 128-bit file ID.
    package var byNameFallbackCount: UInt64 = 0

    package var streamQueryCallCount: UInt64 = 0
    package var streamQuerySuccessCount: UInt64 = 0
    package var streamQueryEndFallbackCount: UInt64 = 0
    package var streamQueryRetryCount: UInt64 = 0
    package var streamQueryFailureCount: UInt64 = 0
    package var streamBufferGrowthCount: UInt64 = 0
    package var streamBufferAllocationCount: UInt64 = 0
    package var streamBufferAllocationBytes: UInt64 = 0
    package var streamBufferReuseCount: UInt64 = 0
    package var streamMaximumBufferBytes: UInt64 = 0
    package var streamParseFailureCount: UInt64 = 0

    package var reparseEntryCount: UInt64 = 0
    package var reparseFollowAttemptCount: UInt64 = 0
    package var reparseFollowSuccessCount: UInt64 = 0
    package var reparseFollowFailureCount: UInt64 = 0

    package var clockReadCount: UInt64 = 0
    package var directoryQueryNanoseconds: UInt64 = 0
    package var directoryParseNanoseconds: UInt64 = 0
    package var relativeOpenNanoseconds: UInt64 = 0
    package var identityQueryNanoseconds: UInt64 = 0
    package var folderMeasureQueryNanoseconds: UInt64 = 0
    package var standardQueryNanoseconds: UInt64 = 0
    package var statQueryNanoseconds: UInt64 = 0
    package var byNameQueryNanoseconds: UInt64 = 0
    package var streamQueryNanoseconds: UInt64 = 0
    package var streamParseNanoseconds: UInt64 = 0
    package var reparseWorkNanoseconds: UInt64 = 0
    package var entryConstructionNanoseconds: UInt64 = 0
    package var handleCloseCount: UInt64 = 0
    package var handleCloseNanoseconds: UInt64 = 0
    package var folderReopenNanoseconds: UInt64 = 0
    /// A reopened folder's handle closing, once its listing and its last
    /// child folder's reopen are done; `handleCloseCount` counts
    /// entry handles only.
    package var folderHandleCloseCount: UInt64 = 0
    package var folderHandleCloseNanoseconds: UInt64 = 0

    mutating func add(_ other: Self) {
        rootCount &+= other.rootCount
        solidStateRootCount &+= other.solidStateRootCount
        unknownMediaRootCount &+= other.unknownMediaRootCount
        directoryCount &+= other.directoryCount
        parsedRecordCount &+= other.parsedRecordCount
        processedEntryCount &+= other.processedEntryCount
        constructedEntryCount &+= other.constructedEntryCount
        metadataOpenSkippedCount &+= other.metadataOpenSkippedCount
        entryMetadataFailureCount &+= other.entryMetadataFailureCount
        metadataPipelineDirectoryCount &+=
            other.metadataPipelineDirectoryCount
        metadataPipelineEntryCount &+= other.metadataPipelineEntryCount
        metadataPipelineWorkerCount &+= other.metadataPipelineWorkerCount
        metadataPipelineMaximumWidth = max(
            metadataPipelineMaximumWidth,
            other.metadataPipelineMaximumWidth
        )
        directoryQueryCallCount &+= other.directoryQueryCallCount
        legacyDirectoryQueryCount &+= other.legacyDirectoryQueryCount
        directoryQuerySuccessCount &+= other.directoryQuerySuccessCount
        directoryQueryEndCount &+= other.directoryQueryEndCount
        directoryQueryFailureCount &+= other.directoryQueryFailureCount
        directoryQueryBufferBytes &+= other.directoryQueryBufferBytes
        directoryBufferAllocationCount &+= other.directoryBufferAllocationCount
        directoryParsedBytes &+= other.directoryParsedBytes
        maximumDirectoryParsedBytes = max(
            maximumDirectoryParsedBytes,
            other.maximumDirectoryParsedBytes
        )
        directoryParseFailureCount &+= other.directoryParseFailureCount
        relativeOpenCallCount &+= other.relativeOpenCallCount
        relativeOpenSuccessCount &+= other.relativeOpenSuccessCount
        relativeOpenFailureCount &+= other.relativeOpenFailureCount
        entryRelativeOpenCallCount &+= other.entryRelativeOpenCallCount
        reparseFollowOpenCallCount &+= other.reparseFollowOpenCallCount
        folderReopenCallCount &+= other.folderReopenCallCount
        identityQueryCallCount &+= other.identityQueryCallCount
        identityQuerySuccessCount &+= other.identityQuerySuccessCount
        identityQueryFailureCount &+= other.identityQueryFailureCount
        legacyIdentityQueryCount &+= other.legacyIdentityQueryCount
        folderMeasureQueryCallCount &+= other.folderMeasureQueryCallCount
        folderMeasureQuerySuccessCount &+= other.folderMeasureQuerySuccessCount
        folderMeasureQueryFailureCount &+= other.folderMeasureQueryFailureCount
        standardQueryCallCount &+= other.standardQueryCallCount
        standardQuerySuccessCount &+= other.standardQuerySuccessCount
        standardQueryFailureCount &+= other.standardQueryFailureCount
        statQueryCallCount &+= other.statQueryCallCount
        statQuerySuccessCount &+= other.statQuerySuccessCount
        statQueryFailureCount &+= other.statQueryFailureCount
        byNameQueryCallCount &+= other.byNameQueryCallCount
        byNameQuerySuccessCount &+= other.byNameQuerySuccessCount
        byNameQueryFailureCount &+= other.byNameQueryFailureCount
        byNameFallbackCount &+= other.byNameFallbackCount
        streamQueryCallCount &+= other.streamQueryCallCount
        streamQuerySuccessCount &+= other.streamQuerySuccessCount
        streamQueryEndFallbackCount &+= other.streamQueryEndFallbackCount
        streamQueryRetryCount &+= other.streamQueryRetryCount
        streamQueryFailureCount &+= other.streamQueryFailureCount
        streamBufferGrowthCount &+= other.streamBufferGrowthCount
        streamBufferAllocationCount &+= other.streamBufferAllocationCount
        streamBufferAllocationBytes &+= other.streamBufferAllocationBytes
        streamBufferReuseCount &+= other.streamBufferReuseCount
        streamMaximumBufferBytes = max(
            streamMaximumBufferBytes,
            other.streamMaximumBufferBytes
        )
        streamParseFailureCount &+= other.streamParseFailureCount
        reparseEntryCount &+= other.reparseEntryCount
        reparseFollowAttemptCount &+= other.reparseFollowAttemptCount
        reparseFollowSuccessCount &+= other.reparseFollowSuccessCount
        reparseFollowFailureCount &+= other.reparseFollowFailureCount
        clockReadCount &+= other.clockReadCount
        directoryQueryNanoseconds &+= other.directoryQueryNanoseconds
        directoryParseNanoseconds &+= other.directoryParseNanoseconds
        relativeOpenNanoseconds &+= other.relativeOpenNanoseconds
        identityQueryNanoseconds &+= other.identityQueryNanoseconds
        folderMeasureQueryNanoseconds &+= other.folderMeasureQueryNanoseconds
        standardQueryNanoseconds &+= other.standardQueryNanoseconds
        statQueryNanoseconds &+= other.statQueryNanoseconds
        byNameQueryNanoseconds &+= other.byNameQueryNanoseconds
        streamQueryNanoseconds &+= other.streamQueryNanoseconds
        streamParseNanoseconds &+= other.streamParseNanoseconds
        reparseWorkNanoseconds &+= other.reparseWorkNanoseconds
        entryConstructionNanoseconds &+= other.entryConstructionNanoseconds
        handleCloseCount &+= other.handleCloseCount
        handleCloseNanoseconds &+= other.handleCloseNanoseconds
        folderReopenNanoseconds &+= other.folderReopenNanoseconds
        folderHandleCloseCount &+= other.folderHandleCloseCount
        folderHandleCloseNanoseconds &+= other.folderHandleCloseNanoseconds
    }
}

package final class WindowsScannerAttribution: @unchecked Sendable {
    private let lock = NSLock()
    private var value = WindowsScannerAttributionSnapshot()

    package init() {}

    func record(_ sample: WindowsScannerAttributionSnapshot) {
        lock.lock()
        value.add(sample)
        lock.unlock()
    }

    package func snapshot() -> WindowsScannerAttributionSnapshot {
        lock.lock()
        let snapshot = value
        lock.unlock()
        return snapshot
    }
}

extension WindowsScannerAttributionSnapshot {
    /// Runs `body` with a pointer to `sample`, a value in the caller's frame,
    /// or with nil when attribution is off and there is no sample. The caller
    /// records the sample once, at the end of its listing, instead of making
    /// an object per listing (as on macOS and Linux).
    static func with<Result>(
        _ sample: inout Self?,
        _ body: (UnsafeMutablePointer<Self>?) throws -> Result
    ) rethrows -> Result {
        guard sample != nil else { return try body(nil) }
        return try withUnsafeMutablePointer(to: &sample!, body)
    }
}
