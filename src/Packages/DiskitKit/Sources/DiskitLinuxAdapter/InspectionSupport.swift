import CDiskitLinux
import DiskitScanner
import Glibc

extension LinuxMetadataAdapter {
    func inspectionResolver(
        atPath rootPath: String,
        expectedRoot: LinuxFileIdentity
    ) -> InspectionResolver {
        InspectionResolver { path, expected in
            let initial = try Self.openInspectionTarget(
                rootPath: rootPath,
                expectedRoot: expectedRoot,
                path: path,
                expected: expected
            )
            try initial.validate()
            return AdapterInspectionTarget {
                let current = try Self.openInspectionTarget(
                    rootPath: rootPath,
                    expectedRoot: expectedRoot,
                    path: path,
                    expected: expected
                )
                try current.validate()
            }
        }
    }

    private static func openInspectionTarget(
        rootPath: String,
        expectedRoot: LinuxFileIdentity,
        path: [[UInt8]],
        expected: AdapterInspectionIdentity
    ) throws -> LinuxInspectionDescriptorLease {
        let rootDescriptor = rootPath.withCString(du_linux_open_root)
        guard rootDescriptor >= 0 else {
            throw LinuxAdapterError.io(operation: "open inspection root", code: errno)
        }
        var current = rootDescriptor
        defer {
            if current != rootDescriptor { close(rootDescriptor) }
        }
        do {
            let adapter = LinuxMetadataAdapter()
            let root = try adapter.fileMetadata(descriptor: current)
            guard root.identity == expectedRoot else {
                throw LinuxAdapterError.rootReplaced
            }
            for (index, component) in path.enumerated() {
                guard isValidInspectionComponent(component) else {
                    throw LinuxAdapterError.invalidRoot
                }
                let isLast = index == path.count - 1
                var next = withNullTerminatedName(component) { name in
                    isLast
                        ? du_linux_open_child_no_follow(current, name)
                        : du_linux_open_child_directory(current, name)
                }
                // ELOOP is the no-symlinks open refusing a link. A link on the
                // way is one the scan followed, since a scanned path passes
                // through no other; the path up to it is resolved as the scan
                // resolved it, following links but confined beneath the root.
                // The item's identity is still checked below.
                if next < 0, errno == ELOOP, !isLast {
                    next = withNullTerminatedPath(path[...index]) {
                        du_linux_open_beneath(rootDescriptor, $0)
                    }
                }
                guard next >= 0 else {
                    throw LinuxAdapterError.io(
                        operation: "open inspection target",
                        code: errno
                    )
                }
                if current != rootDescriptor { close(current) }
                current = next
            }
            let metadata = try adapter.fileMetadata(descriptor: current)
            guard metadata.identity.scope.low == expected.high,
                  metadata.identity.inode == expected.low else {
                throw LinuxAdapterError.rootReplaced
            }
            return LinuxInspectionDescriptorLease(descriptor: current, expected: expected)
        } catch {
            close(current)
            throw error
        }
    }

    private static func isValidInspectionComponent(_ bytes: [UInt8]) -> Bool {
        !bytes.isEmpty
            && bytes != [46]
            && bytes != [46, 46]
            && !bytes.contains(0)
            && !bytes.contains(47)
    }
}

private final class LinuxInspectionDescriptorLease: @unchecked Sendable {
    private let descriptor: Int32
    private let expected: AdapterInspectionIdentity

    init(descriptor: Int32, expected: AdapterInspectionIdentity) {
        self.descriptor = descriptor
        self.expected = expected
    }

    deinit { close(descriptor) }

    func validate() throws {
        let metadata = try LinuxMetadataAdapter().fileMetadata(descriptor: descriptor)
        guard metadata.identity.scope.low == expected.high,
              metadata.identity.inode == expected.low else {
            throw LinuxAdapterError.rootReplaced
        }
    }
}
