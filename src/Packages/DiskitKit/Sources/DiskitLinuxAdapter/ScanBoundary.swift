import DiskitScanner
import Glibc

/// What a scan lists its folders with: the adapter and the scan's change
/// monitor. Every folder handle the scan makes holds it, so the scanner's
/// closure for a folder holds only the handle.
final class LinuxScanTraversal: Sendable {
    let adapter: LinuxMetadataAdapter
    let monitor: LinuxInvalidationMonitor?

    init(adapter: LinuxMetadataAdapter, monitor: LinuxInvalidationMonitor?) {
        self.adapter = adapter
        self.monitor = monitor
    }
}

private actor LinuxRootTokenUse {
    private var consumed = false

    func consume(
        _ operation: @Sendable () throws -> ResolvedScanRoot
    ) throws -> ResolvedScanRoot {
        guard !consumed else { throw ScanStartError.invalidOrExpiredRootToken }
        consumed = true
        return try operation()
    }
}

extension LinuxMetadataAdapter {
    public func scanRootToken(atPath path: String) -> ScanRootToken {
        scanRootToken(atPath: path, mountInfo: nil)
    }

    func scanRootToken(atPath path: String, mountInfo: String?) -> ScanRootToken {
        let use = LinuxRootTokenUse()
        return ScanRootToken { [self] in
            do {
                return try await use.consume {
                    try resolvedScanRoot(atPath: path, mountInfo: mountInfo)
                }
            } catch let error as ScanStartError {
                throw error
            } catch let error as LinuxAdapterError {
                throw scanStartError(for: error)
            } catch {
                throw ScanStartError.unavailableRoot
            }
        }
    }

    func resolvedScanRoot(atPath path: String, mountInfo: String?) throws -> ResolvedScanRoot {
        let resolved = try resolveRoot(atPath: path)
        let source = Self.mountSource(
            metadata: resolved.fileMetadata,
            mountInfo: mountInfo
        )
        let mediaClass: ScanMediaClass = switch mediaClassificationStrategy {
        case .automatic:
            source?.mediaClass ?? .localUnknown
        case .localUnknownControl:
            source?.mediaClass == .nonLocal ? .nonLocal : .localUnknown
        }
        scannerAttribution?.record(mediaClass: mediaClass)
        let rootLease = resolved.directory.rootLease
        let invalidationMonitor = mediaClass == .nonLocal
            ? nil
            : LinuxInvalidationMonitor(root: rootLease, rootPath: path)
        resolved.directory.isWatched =
            invalidationMonitor?.addWatch(descriptor: resolved.directory.descriptor, path: nil) == true
        resolved.directory.scan = LinuxScanTraversal(adapter: self, monitor: invalidationMonitor)
        var root = ResolvedScanRoot(
            record: resolved.metadata.discoveredEntry,
            directory: Self.traversalDirectory(resolved.directory),
            metric: .allocatedBytes,
            mediaClass: mediaClass,
            reconciliation: reconciliationSource(
                atPath: path,
                descriptor: resolved.directory.descriptor,
                metadata: resolved.fileMetadata,
                mountSource: source
            ),
            invalidation: invalidationMonitor?.source { [adapter = LinuxMetadataAdapter()] changed in
                Self.restat(changed, root: rootLease, rootPath: path, adapter: adapter)
            },
            inspection: inspectionResolver(
                atPath: path,
                expectedRoot: resolved.directory.identity
            ),
            traversalIdentity: traversalIdentity(resolved.directory)
        )
        // A listing reports only its metadata time; the scanner times it.
        root.scannerTimesListings = true
        return root
    }

    /// A scanned folder, for the scanner. The closure holds only the handle,
    /// which carries the scan's adapter and monitor: Swift uses a lone class
    /// reference as a closure's context, so no context object is made for
    /// each folder.
    private static func traversalDirectory(_ handle: LinuxDirectoryHandle) -> TraversalDirectory {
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
        _ handle: LinuxDirectoryHandle,
        monitor: LinuxInvalidationMonitor?,
        linkPolicy: LinkPolicy,
        mountPolicy: MountPolicy,
        blocks: TraversalBlocks
    ) throws -> TraversalEnumeration {
        @Sendable func entry(_ entry: LinuxEntry) -> TraversalEntry {
            TraversalEntry(
                record: entry.discoveredEntry,
                issues: entry.issues.map(portableIssue),
                directory: entry.directory.map(Self.traversalDirectory),
                traversalIdentity: entry.directory.map(traversalIdentity)
            )
        }
        let result: (entries: TraversalListing?, issues: [LinuxEntryIssue], stageTimings: TraversalStageTimings)
        do {
            // The entries go into a pooled listing, lent to the scanner with
            // the folder's names instead of a new array and buffer;
            // each full block of a wide folder goes ahead of the listing's
            // end in one, and its later blocks go as parts an
            // idle worker makes, lending its scratch's entries in one.
            result = try enumerate(
                handle,
                linkPolicy: linkPolicy,
                mountPolicy: mountPolicy,
                invalidationMonitor: monitor,
                streams: true,
                deliver: { scratch in
                    blocks.deliver(TraversalEnumeration(
                        lending: directoryBuffers.lend(scratch, entry),
                        issues: [],
                        stageTimings: nil
                    ))
                },
                offer: { part in
                    blocks.deliver(part: {
                        let (scratch, metadata) = part()
                        defer { directoryBuffers.checkIn(scratch) }
                        return TraversalEnumeration(
                            lending: directoryBuffers.lend(scratch, entry),
                            issues: [],
                            stageTimings: TraversalStageTimings(
                                directoryEnumeration: .zero,
                                adapterMetadata: metadata
                            )
                        )
                    })
                }
            ) { scratch in
                directoryBuffers.lend(scratch, entry)
            }
        } catch let error as LinuxAdapterError {
            throw TraversalEnumerationFailure(issue: portableIssue(error))
        }
        return TraversalEnumeration(
            lending: result.entries,
            issues: result.issues.map(portableIssue),
            stageTimings: result.stageTimings
        )
    }

    private func traversalIdentity(_ handle: LinuxDirectoryHandle) -> StorageIdentity {
        .hardLink(StorageObjectKey(
            scope: handle.identity.scope,
            object: handle.identity.inode
        ))
    }

    private func portableIssue(_ error: LinuxAdapterError) -> EntryIssue {
        switch error {
        case .authorizationDenied: .permissionDenied
        case .rootUnavailable, .rootReplaced: .vanishedOrReplaced
        case let .io(_, code): code == EACCES || code == EPERM
            ? .permissionDenied
            : .recoverableIO(code: code)
        case .invalidRoot, .unsupportedRootKind: .unsupportedMetadata
        }
    }

    private func portableIssue(_ issue: LinuxEntryIssue) -> EntryIssue {
        switch issue {
        case .permissionDenied: .permissionDenied
        case .vanished, .replaced: .vanishedOrReplaced
        case .metadataUnavailable: .unsupportedMetadata
        case .mountBoundary: .mountBoundary
        case .targetOutsideRoot, .brokenSymbolicLink: .externalSymbolicLink
        case let .recoverableIO(code): .recoverableIO(code: code)
        }
    }

    private func scanStartError(for error: LinuxAdapterError) -> ScanStartError {
        switch error {
        case .invalidRoot: .invalidOrExpiredRootToken
        case .unsupportedRootKind: .unsupportedRootKind
        case .authorizationDenied: .authorizationFailure
        case .rootUnavailable, .rootReplaced, .io: .unavailableRoot
        }
    }
}
