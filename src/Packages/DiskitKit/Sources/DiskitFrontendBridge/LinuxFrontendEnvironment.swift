#if os(Linux)
import DiskitFrontendCore
import DiskitLinuxAdapter
import DiskitProductCore
import DiskitScanner

extension FrontendEnvironment {
    static func native() -> Self {
        let adapter = LinuxMetadataAdapter()
        var environment = Self(scanRoot: { adapter.scanRootToken(atPath: $0) })
        environment.supportsFileTypeGrouping = true
        environment.presentationDepth = PresentationPolicy.hierarchyDepth
        environment.presentationFraction = PresentationPolicy.smallObjectFraction
        environment.inspectionPath = { target, root, node in
            // The shared session has revalidated this retained identity. Opening
            // the scan root is allowed; the mutation helper still rejects it.
            if node == NodeID(rawValue: 0), target.relativePathComponents.isEmpty { return root }
            return try LinuxGatheredActions.path(for: target, root: root)
        }
        environment.prepareGathered = { target, root in
            let path = try LinuxGatheredActions.path(for: target, root: root)
            let identity = try LinuxGatheredActions.captureScannedIdentity(path, of: target)
            return FrontendGatheredTarget { action, destination, decide in
                try await LinuxGatheredActions.perform(action: action, source: path,
                    identity: identity, destination: destination,
                    revalidate: { try await target.revalidate() }, decide: decide)
            }
        }
        return environment
    }
}

/// The UI language's `operation.copy-suffix` and `operation.copy-number` text
/// (UTF-8), which Keep Both names on disk follow. Null
/// arguments are ignored.
@_cdecl("du_frontend_copy_names")
public func duFrontendCopyNames(_ suffix: UnsafePointer<CChar>?, _ number: UnsafePointer<CChar>?) {
    guard let suffix, let number else { return }
    let names = (suffix: String(cString: suffix), number: String(cString: number))
    LinuxGatheredActions.copyNames.withLock { $0 = names }
}
#endif
