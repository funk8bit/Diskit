import Darwin
import DiskitScanner
import FileProvider
import IOKit

/// What a scan lists its folders with: the adapter and the scan's change
/// monitor. Every folder handle the scan makes holds it, so the scanner's
/// closure for a folder holds only the handle.
final class MacScanTraversal: Sendable {
    let adapter: MacMetadataAdapter
    let monitor: FSEventsInvalidationMonitor?

    init(adapter: MacMetadataAdapter, monitor: FSEventsInvalidationMonitor?) {
        self.adapter = adapter
        self.monitor = monitor
    }
}

private actor RootTokenUse {
    private var consumed = false

    func consume(
        _ operation: @Sendable () throws -> ResolvedMacRoot
    ) throws -> ResolvedMacRoot {
        guard !consumed else { throw ScanStartError.invalidOrExpiredRootToken }
        consumed = true
        return try operation()
    }
}

extension MacMetadataAdapter {
    /// Creates a single-use capability without exposing the selected path to
    /// the portable scanner target. Validation remains deferred until start.
    public func scanRootToken(atPath path: String) -> ScanRootToken {
        let use = RootTokenUse()
        return ScanRootToken(consumeInMetric: { [self] metric in
            let resolved: ResolvedMacRoot
            do {
                try Self.prepareProcessForMetadataOnlyScanning()
                let fileProviderManaged = try await isFileProviderManaged(atPath: path)
                resolved = try await use.consume {
                    try resolveRoot(
                        atPath: path,
                        fileProviderManaged: fileProviderManaged,
                        metric: metric
                    )
                }
            } catch let error as ScanStartError {
                throw error
            } catch let error as MacAdapterError {
                throw scanStartError(for: error)
            } catch {
                throw ScanStartError.unavailableRoot
            }
            let media: ScanMediaClass = resolved.metadata.scanSource == .localAllocated
                ? mediaClass(mountedFrom: resolved.localVolumeSource)
                : .nonLocal
            let supportsLocalSnapshotFeatures = media != .nonLocal
            let monitor = supportsLocalSnapshotFeatures ? invalidationMonitor(atPath: path, root: resolved) : nil
            resolved.directory.scan = MacScanTraversal(adapter: self, monitor: monitor)
            var root = ResolvedScanRoot(
                record: resolved.metadata.discoveredEntry,
                directory: Self.traversalDirectory(resolved.directory),
                metric: resolved.metadata.scanSource.metric,
                mediaClass: media,
                // Measured fastest on macOS solid state: more
                // folders at once contend in the kernel, taking longer and
                // more CPU. simplified: one Mac's measurement; a core-count
                // formula needs measurements on other Macs.
                defaultConcurrentDirectories: media == .localSolidState ? 6 : nil,
                reconciliation: supportsLocalSnapshotFeatures ? reconciliationSource(
                    atPath: path,
                    isVolumeRoot: resolved.metadata.isVolumeRoot
                ) : nil,
                invalidation: monitor?.source(),
                inspection: inspectionResolver(
                    atPath: path,
                    expectedRoot: resolved.directory.identity
                ),
                traversalIdentity: traversalIdentity(resolved.directory)
            )
            // A listing reports only its metadata time; the scanner times it.
            root.scannerTimesListings = true
            return root
        })
    }

    private func isFileProviderManaged(atPath path: String) async throws -> Bool {
        try await withCheckedThrowingContinuation { continuation in
            NSFileProviderManager.getIdentifierForUserVisibleFile(
                at: URL(fileURLWithPath: path)
            ) { itemIdentifier, domainIdentifier, error in
                if let error = error as NSError?,
                   error.domain == NSCocoaErrorDomain,
                   error.code == NSFileNoSuchFileError {
                    // The namespace lookup reports an ordinary URL outside all
                    // provider domains as "no such file". Root resolution still
                    // independently validates whether the filesystem item exists.
                    continuation.resume(returning: false)
                } else if error != nil {
                    continuation.resume(throwing: ScanStartError.unsupportedMetricSource)
                } else {
                    continuation.resume(returning: itemIdentifier != nil && domainIdentifier != nil)
                }
            }
        }
    }

    /// A scanned folder, for the scanner. The closure holds only the handle,
    /// which carries the scan's adapter and monitor: Swift uses a lone class
    /// reference as a closure's context, so no context object is made for
    /// each folder.
    private static func traversalDirectory(_ handle: MacDirectoryHandle) -> TraversalDirectory {
        TraversalDirectory.listedInBlocks { linkPolicy, mountPolicy, blocks in
            guard let scan = handle.scan else {
                preconditionFailure("a scanned folder's handle carries its scan")
            }
            return try scan.adapter.scanEnumeration(
                handle,
                monitor: scan.monitor,
                linkPolicy: linkPolicy,
                mountPolicy: mountPolicy,
                blocks: blocks
            )
        }
    }

    private func scanEnumeration(
        _ handle: MacDirectoryHandle,
        monitor: FSEventsInvalidationMonitor?,
        linkPolicy: LinkPolicy,
        mountPolicy: MountPolicy,
        blocks: TraversalBlocks
    ) throws -> TraversalEnumeration {
        func entry(_ entry: MacEntry) -> TraversalEntry {
            // FSEvents reports a followed folder's changes at its real
            // path only; the monitor reports them at the link's too.
            if let monitor, entry.flags.contains(.followedSymbolicLink), let directory = entry.directory {
                monitor.addAlias(linkComponents: directory.relativeComponents)
            }
            return TraversalEntry(
                record: entry.discoveredEntry,
                issues: entry.issues.map(portableIssue),
                directory: entry.directory.map(Self.traversalDirectory),
                traversalIdentity: entry.directory.map(traversalIdentity)
            )
        }
        let result: Listed<TraversalListing?>
        do {
            // The entries go into a pooled listing, lent to the scanner with
            // the folder's names instead of a new array and buffer;
            // each full block of a wide folder goes ahead of the listing's
            // end in one.
            result = try enumerate(
                handle,
                linkPolicy: linkPolicy,
                mountPolicy: mountPolicy,
                streams: true,
                deliver: { names, pending in
                    blocks.deliver(TraversalEnumeration(
                        lending: bulkBuffers.lend(names: &names, pending: &pending, entry),
                        issues: [],
                        stageTimings: nil
                    ))
                }
            ) { names, pending in
                bulkBuffers.lend(names: &names, pending: &pending, entry)
            }
        } catch let error as MacAdapterError {
            throw TraversalEnumerationFailure(issue: portableIssue(error))
        }
        return TraversalEnumeration(
            lending: result.entries,
            issues: result.issues.map(portableIssue),
            stageTimings: result.stageTimings
        )
    }

    private func traversalIdentity(_ handle: MacDirectoryHandle) -> StorageIdentity {
        .hardLink(StorageObjectKey(
            scope: handle.scope,
            object: handle.identity.object
        ))
    }

    private func portableIssue(_ error: MacAdapterError) -> EntryIssue {
        switch error {
        case .authorizationDenied: .permissionDenied
        case .rootUnavailable, .rootReplaced: .vanishedOrReplaced
        case let .metadataOnlyPolicyUnavailable(code): .recoverableIO(code: code)
        case let .io(_, code): code == EDEADLK
            ? .materializationRequired
            : .recoverableIO(code: code)
        case .invalidRoot, .unsupportedRootKind: .unsupportedMetadata
        }
    }

    private func portableIssue(_ issue: MacEntryIssue) -> EntryIssue {
        switch issue {
        case .permissionDenied: .permissionDenied
        case .vanished, .replaced: .vanishedOrReplaced
        case .metadataUnavailable: .unsupportedMetadata
        case .mountBoundary: .mountBoundary
        case .targetOutsideRoot, .brokenSymbolicLink: .externalSymbolicLink
        case .providerSizeOmitted: .providerSizeOmitted
        case .materializationRequired: .materializationRequired
        case let .recoverableIO(code): .recoverableIO(code: code)
        }
    }

    private func scanStartError(for error: MacAdapterError) -> ScanStartError {
        switch error {
        case .invalidRoot: .invalidOrExpiredRootToken
        case .unsupportedRootKind: .unsupportedRootKind
        case .authorizationDenied: .authorizationFailure
        case .rootUnavailable, .rootReplaced, .io: .unavailableRoot
        case .metadataOnlyPolicyUnavailable: .unsupportedMetricSource
        }
    }

    func mediaClass(mountedFrom: String?) -> ScanMediaClass {
        guard let mountedFrom else { return .nonLocal }
        guard mountedFrom.hasPrefix("/dev/") else { return .localUnknown }
        let bsdName = String(mountedFrom.dropFirst(5))
        let matching = bsdName.withCString { name in
            IOBSDNameMatching(kIOMainPortDefault, 0, name)
        }
        let service = IOServiceGetMatchingService(kIOMainPortDefault, matching)
        guard service != IO_OBJECT_NULL else { return .localUnknown }
        defer { IOObjectRelease(service) }
        let property = IORegistryEntrySearchCFProperty(
            service,
            kIOServicePlane,
            "Solid State" as CFString,
            kCFAllocatorDefault,
            IOOptionBits(kIORegistryIterateParents | kIORegistryIterateRecursively)
        )
        if let solidState = property as? Bool {
            return solidState ? .localSolidState : .localUnknown
        }
        let deviceCharacteristics = IORegistryEntrySearchCFProperty(
            service,
            kIOServicePlane,
            "Device Characteristics" as CFString,
            kCFAllocatorDefault,
            IOOptionBits(kIORegistryIterateParents | kIORegistryIterateRecursively)
        )
        return mediumIsSolidState(deviceCharacteristics)
            ? .localSolidState
            : .localUnknown
    }

    func mediumIsSolidState(_ deviceCharacteristics: CFTypeRef?) -> Bool {
        guard let values = deviceCharacteristics as? [String: Any],
              let medium = values["Medium Type"] as? String else {
            return false
        }
        return medium.caseInsensitiveCompare("Solid State") == .orderedSame
    }
}
