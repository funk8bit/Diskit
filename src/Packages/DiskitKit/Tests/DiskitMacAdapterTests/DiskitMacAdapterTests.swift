import Darwin
import DiskitLocalization
import DiskitScanner
import Foundation
@testable import DiskitMacAdapter
import XCTest

private final class BulkReaderFailureState: @unchecked Sendable {
    private let lock = NSLock()
    private var callCount = 0

    func shouldFail() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        callCount += 1
        return callCount > 1
    }
}

/// A getattrlist(2) reply packed as its manual page documents: fixed-size
/// values in request order after the returned set, where an attribute the
/// filesystem marks invalid is left out of the returned set and gets a
/// default-valued slot only under FSOPT_PACK_INVAL_ATTRS.
private struct SyntheticAttributeReply {
    let packsInvalidAttributes: Bool
    var returned = attribute_set_t()
    var values: [UInt8] = []

    /// A nil `value` is an attribute the filesystem marks invalid.
    mutating func pack<Value: FixedWidthInteger>(
        _ value: Value?,
        for attribute: Int32,
        requested: attrgroup_t,
        returnedIn group: WritableKeyPath<attribute_set_t, attrgroup_t>
    ) {
        let bit = attrgroup_t(attribute)
        guard requested & bit != 0 else { return }
        if value != nil { returned[keyPath: group] |= bit }
        guard let slot = value ?? (packsInvalidAttributes ? 0 : nil) else { return }
        withUnsafeBytes(of: slot) { values.append(contentsOf: $0) }
    }

    /// The reply bytes: length, returned set, values, then `trailing` data,
    /// padded to the 8-byte alignment of a bulk record.
    func bytes(trailing: [UInt8] = []) -> [UInt8] {
        var body = withUnsafeBytes(of: returned) { Array($0) } + values + trailing
        body += [UInt8](repeating: 0, count: (8 - (body.count + 4) % 8) % 8)
        return withUnsafeBytes(of: UInt32(body.count + 4)) { Array($0) } + body
    }
}

private final class PackageClassificationInvocationState: @unchecked Sendable {
    private let lock = NSLock()
    private var oracleCalls = 0
    private var acceleratorCalls = 0

    func oracleResult(_ value: Bool) -> Bool {
        lock.lock()
        oracleCalls += 1
        lock.unlock()
        return value
    }

    func recordAcceleratorCall() {
        lock.lock()
        acceleratorCalls += 1
        lock.unlock()
    }

    func counts() -> (oracle: Int, accelerator: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (oracleCalls, acceleratorCalls)
    }
}

/// Set once by work that may block; read by a test that waits a bounded time.
private final class CompletionFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Result<Void, Error>?

    func finish(_ result: Result<Void, Error>) { lock.withLock { value = result } }
    var result: Result<Void, Error>? { lock.withLock { value } }
}

final class DiskitMacAdapterTests: XCTestCase {
    private var fixtureURL: URL!

    /// Runs `work` detached and waits at most `seconds` for it, so a blocking
    /// regression fails the test instead of hanging it.
    private func finishes(
        within seconds: Int = 10,
        _ work: @escaping @Sendable () async throws -> Void
    ) async throws -> Result<Void, Error>? {
        let flag = CompletionFlag()
        Task.detached {
            do { try await work(); flag.finish(.success(())) } catch { flag.finish(.failure(error)) }
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(seconds))
        while flag.result == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        return flag.result
    }

    private func completedScan(linkPolicy: LinkPolicy = .doNotFollow) async throws -> (ScanService, ScanHandle) {
        let service = ScanService()
        let handle = try await service.startScan(ScanRequest(
            root: MacMetadataAdapter().scanRootToken(atPath: fixtureURL.path),
            linkPolicy: linkPolicy
        ))
        for await event in handle.events {
            if event.isTraversalTerminal { break }
        }
        return (service, handle)
    }

    private func node(named name: String, service: ScanService, handle: ScanHandle) async throws -> NodeID {
        let hierarchy = try await service.projection(HierarchyQuery(
            scan: handle.id,
            focusedNode: NodeID(rawValue: 0),
            visibleDepth: 1
        ))
        return try XCTUnwrap(hierarchy.items.first { $0.displayName == name }?.record.id)
    }

    /// The identity a hard-linked file at `url` must carry, from `lstat` alone.
    private func hardLinkIdentity(at url: URL) throws -> StorageIdentity {
        var status = stat()
        guard lstat(url.path, &status) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return .hardLink(StorageObjectKey(
            scope: VolumeScopeID(low: unsignedDeviceID(status.st_dev)),
            object: UInt64(status.st_ino)
        ))
    }

    override func setUpWithError() throws {
        fixtureURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("DiskitMacAdapterTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: fixtureURL, withIntermediateDirectories: false)
    }

    override func tearDownWithError() throws {
        if let fixtureURL {
            try? FileManager.default.removeItem(at: fixtureURL)
        }
        fixtureURL = nil
    }

    func testRootResolutionRejectsFilesAndSymlinks() throws {
        let adapter = MacMetadataAdapter()
        let file = fixtureURL.appendingPathComponent("file")
        XCTAssertTrue(FileManager.default.createFile(atPath: file.path, contents: Data()))
        XCTAssertThrowsError(try adapter.resolveRoot(atPath: file.path)) { error in
            XCTAssertEqual(error as? MacAdapterError, .unsupportedRootKind)
        }

        let link = fixtureURL.appendingPathComponent("root-link")
        XCTAssertEqual(symlink(fixtureURL.path, link.path), 0)
        XCTAssertThrowsError(try adapter.resolveRoot(atPath: link.path)) { error in
            XCTAssertEqual(error as? MacAdapterError, .invalidRoot)
        }
    }

    // An adapter failure reaches people as catalog text, with the
    // system's text for an errno code; the English operation name stays in
    // the Swift description.
    func testAdapterErrorsReachPeopleAsCatalogText() {
        let io = ProductMessage(error: MacAdapterError.io(operation: "open inspection target", code: ENOENT))
        XCTAssertEqual(io.key, .issues_errno_detail)
        XCTAssertEqual(io.arguments, ["code": String(ENOENT), "detail": String(cString: strerror(ENOENT))])
        XCTAssertFalse(io.english.contains("inspection"), io.english)
        XCTAssertEqual(ProductMessage(error: MacAdapterError.rootReplaced).key, .scan_error_root_lost)
        XCTAssertEqual(ProductMessage(error: MacAdapterError.authorizationDenied).key, .scan_error_access_denied)
    }

    // A FIFO or device root must be refused by its kind without being opened:
    // opening a FIFO for reading blocks until a writer opens it, and a scan
    // start that has not returned cannot be cancelled.
    func testRootResolutionRejectsFIFOAndDeviceRootsWithoutOpeningThem() async throws {
        let fifo = fixtureURL.appendingPathComponent("pipe").path
        XCTAssertEqual(mkfifo(fifo, 0o600), 0)
        for path in [fifo, "/dev/null"] {
            let result = try await finishes { _ = try MacMetadataAdapter().resolveRoot(atPath: path) }
            let outcome = try XCTUnwrap(result, "\(path): root resolution must not block")
            guard case let .failure(error) = outcome else { return XCTFail("\(path): resolved as a folder") }
            XCTAssertEqual(error as? MacAdapterError, .unsupportedRootKind, path)
        }

        let result = try await finishes {
            _ = try await ScanService().startScan(ScanRequest(
                root: MacMetadataAdapter().scanRootToken(atPath: fifo)
            ))
        }
        let outcome = try XCTUnwrap(result, "scan start must not block")
        guard case let .failure(error) = outcome else { return XCTFail("a scan started on a FIFO root") }
        XCTAssertEqual(error as? ScanStartError, .unsupportedRootKind)
    }

    func testSignedDeviceIdentifierPreservesItsRawBits() {
        var status = stat()
        status.st_dev = -1
        status.st_ino = 42

        let adapter = MacMetadataAdapter()
        let identity = adapter.identity(from: status)
        let scope = adapter.volumeScope(from: status)

        XCTAssertEqual(unsignedDeviceID(status.st_dev), UInt64(UInt32.max))
        XCTAssertEqual(identity.device, UInt64(UInt32.max))
        XCTAssertEqual(identity.object, 42)
        XCTAssertEqual(scope, VolumeScopeID(low: UInt64(UInt32.max)))
    }

    func testStartupFirmlinkIdentityMatchesDataNamespaceTarget() async throws {
        guard FileManager.default.fileExists(atPath: "/System/Volumes/Data/Users") else {
            throw XCTSkip("startup Data namespace is unavailable")
        }
        let adapter = MacMetadataAdapter()
        let root = try adapter.resolveRoot(atPath: "/")

        func entry(named name: String, in directory: MacDirectoryHandle) throws -> MacEntry {
            try XCTUnwrap(adapter.enumerate(directory).entries.first { $0.displayName == name })
        }

        let rootUsers = try entry(named: "Users", in: root.directory)
        let system = try entry(named: "System", in: root.directory)
        let volumes = try entry(named: "Volumes", in: try XCTUnwrap(system.directory))
        let data = try entry(named: "Data", in: try XCTUnwrap(volumes.directory))
        let dataUsers = try entry(named: "Users", in: try XCTUnwrap(data.directory))

        XCTAssertEqual(rootUsers.inspectionIdentity, dataUsers.inspectionIdentity)
        XCTAssertEqual(rootUsers.storageIdentity, dataUsers.storageIdentity)

        let store = TreeStore(scanID: ScanID(rawValue: 901), root: root.metadata.discoveredEntry)
        var rootIDs: [String: NodeID] = [:]
        for child in try adapter.enumerate(root.directory).entries {
            rootIDs[child.displayName] = try await store.insert(child.discoveredEntry, under: store.rootID)
        }
        let systemID = try XCTUnwrap(rootIDs["System"])
        let volumesID = try await store.insert(volumes.discoveredEntry, under: systemID)
        let dataID = try await store.insert(data.discoveredEntry, under: volumesID)
        let dataUsersID = try await store.insert(dataUsers.discoveredEntry, under: dataID)
        let dataUsersRecord = try await store.record(dataUsersID)

        XCTAssertTrue(dataUsersRecord.flags.contains(.storageReference))
        XCTAssertTrue(dataUsersRecord.flags.contains(.repeatedDirectory))
        XCTAssertEqual(dataUsersRecord.aggregateBytes, 0)
    }

    func testFallbackEnumerationRetainsKindsAllocationAndRawNames() throws {
        let file = fixtureURL.appendingPathComponent("ordinary.bin")
        XCTAssertTrue(FileManager.default.createFile(atPath: file.path, contents: Data(repeating: 7, count: 4_097)))
        try FileManager.default.createDirectory(
            at: fixtureURL.appendingPathComponent("Folder", isDirectory: true),
            withIntermediateDirectories: false
        )
        try FileManager.default.createDirectory(
            at: fixtureURL.appendingPathComponent("Fixture.app", isDirectory: true),
            withIntermediateDirectories: false
        )
        let fifo = fixtureURL.appendingPathComponent("pipe")
        XCTAssertEqual(mkfifo(fifo.path, 0o600), 0)

        let root = try MacMetadataAdapter().resolveRoot(atPath: fixtureURL.path)
        let result = try MacMetadataAdapter().enumerate(root.directory)
        let entries = Dictionary(uniqueKeysWithValues: result.entries.map { ($0.displayName, $0) })

        XCTAssertEqual(entries["ordinary.bin"]?.kind, .regularFile)
        XCTAssertNotNil(entries["ordinary.bin"]?.reportedBytes)
        XCTAssertNil(entries["ordinary.bin"]?.storageIdentity)
        XCTAssertEqual(entries["ordinary.bin"]?.comparisonName, Array("ordinary.bin".utf8))
        XCTAssertEqual(entries["Folder"]?.kind, .directory)
        XCTAssertNotNil(entries["Folder"]?.directory)
        XCTAssertEqual(entries["Fixture.app"]?.kind, .packageDirectory)
        XCTAssertTrue(entries["Fixture.app"]?.flags.contains(.package) == true)
        XCTAssertEqual(entries["pipe"]?.kind, .other)
        XCTAssertTrue(result.isComplete)
        XCTAssertNotNil(root.metadata.reportedBytes)
        XCTAssertNotNil(root.metadata.storageIdentity)
    }

    func testPackageClassificationAggregateMeasurementUsesFoundationOracle() throws {
        try FileManager.default.createDirectory(
            at: fixtureURL.appendingPathComponent("Folder", isDirectory: true),
            withIntermediateDirectories: false
        )
        try FileManager.default.createDirectory(
            at: fixtureURL.appendingPathComponent("Fixture.app", isDirectory: true),
            withIntermediateDirectories: false
        )
        XCTAssertTrue(FileManager.default.createFile(
            atPath: fixtureURL.appendingPathComponent("file.txt").path,
            contents: Data()
        ))
        let measurements = PackageClassificationMeasurementRecorder()
        let adapter = MacMetadataAdapter(
            packageClassificationStrategy: .foundationOracleOnly,
            packageClassificationMeasurements: measurements
        )

        let root = try adapter.resolveRoot(atPath: fixtureURL.path)
        let entries = try adapter.enumerate(root.directory).entries
        let snapshot = measurements.snapshot()

        XCTAssertEqual(snapshot.callCount, 3)
        XCTAssertEqual(snapshot.fallbackCount, snapshot.callCount)
        XCTAssertEqual(snapshot.positiveCount, 1)
        XCTAssertEqual(entries.first { $0.displayName == "Fixture.app" }?.kind, .packageDirectory)
        XCTAssertGreaterThanOrEqual(snapshot.summedDuration, .zero)
    }

    func testStableIdentityOpportunityMeasurementIsBoundedAndNeverAnswersClassification() throws {
        let descriptor = open(fixtureURL.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        XCTAssertGreaterThanOrEqual(descriptor, 0)
        defer { close(descriptor) }
        let recorder = StableIdentityOpportunityRecorder(capacity: 2)
        let first = FileIdentity(device: 1, object: 1)
        let second = FileIdentity(device: 1, object: 2)
        let overflow = FileIdentity(device: 1, object: 3)

        func classify(_ result: Bool, identity: FileIdentity?) -> Bool {
            MacMetadataAdapter(
                packageClassificationStrategy: .foundationOracleOnly,
                packageClassificationOracle: { _ in result },
                stableIdentityOpportunity: recorder
            ).isPackage(descriptor: descriptor, expectedIdentity: identity)
        }

        XCTAssertTrue(classify(true, identity: first))
        XCTAssertTrue(classify(true, identity: first))
        XCTAssertFalse(classify(false, identity: first))
        XCTAssertFalse(classify(false, identity: second))
        XCTAssertTrue(classify(true, identity: overflow))
        XCTAssertFalse(classify(false, identity: nil))

        let snapshot = recorder.snapshot()
        XCTAssertEqual(snapshot.capacity, 2)
        XCTAssertEqual(snapshot.callsWithIdentity, 5)
        XCTAssertEqual(snapshot.callsWithoutIdentity, 1)
        XCTAssertEqual(snapshot.uniqueIdentities, 2)
        XCTAssertEqual(snapshot.repeatCalls, 2)
        XCTAssertEqual(snapshot.repeatedPositiveCalls, 1)
        XCTAssertEqual(snapshot.conflictingResults, 1)
        XCTAssertEqual(snapshot.untrackedAfterCapacity, 1)
    }

    func testPackageClassificationTriStateUsesDefiniteResultsWithoutFallback() throws {
        let descriptor = open(fixtureURL.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        XCTAssertGreaterThanOrEqual(descriptor, 0)
        defer { close(descriptor) }
        var status = stat()
        XCTAssertEqual(fstat(descriptor, &status), 0)
        let identity = MacMetadataAdapter().identity(from: status)

        for (decision, expected) in [
            (MacMetadataAdapter.PackageClassificationDecision.package(identity), true),
            (.nonPackage(identity), false),
        ] {
            let invocations = PackageClassificationInvocationState()
            let measurements = PackageClassificationMeasurementRecorder()
            let adapter = MacMetadataAdapter(
                packageClassificationMeasurements: measurements,
                packageClassificationAccelerator: { _, _ in
                    invocations.recordAcceleratorCall()
                    return decision
                },
                packageClassificationOracle: { _ in invocations.oracleResult(!expected) }
            )

            XCTAssertEqual(
                adapter.isPackage(descriptor: descriptor, expectedIdentity: identity),
                expected
            )
            XCTAssertEqual(invocations.counts().accelerator, 1)
            XCTAssertEqual(invocations.counts().oracle, 0)
            let snapshot = measurements.snapshot()
            XCTAssertEqual(snapshot.callCount, 1)
            XCTAssertEqual(snapshot.positiveCount, expected ? 1 : 0)
            XCTAssertEqual(snapshot.fallbackCount, 0)
        }
    }

    func testPackageClassificationEveryUnknownReasonFallsBackToOracle() throws {
        let descriptor = open(fixtureURL.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        XCTAssertGreaterThanOrEqual(descriptor, 0)
        defer { close(descriptor) }
        var status = stat()
        XCTAssertEqual(fstat(descriptor, &status), 0)
        let identity = MacMetadataAdapter().identity(from: status)

        for reason in MacMetadataAdapter.PackageClassificationUnknownReason.allCases {
            let invocations = PackageClassificationInvocationState()
            let measurements = PackageClassificationMeasurementRecorder()
            let adapter = MacMetadataAdapter(
                packageClassificationMeasurements: measurements,
                packageClassificationAccelerator: { _, _ in
                    invocations.recordAcceleratorCall()
                    return .unknown(reason)
                },
                packageClassificationOracle: { _ in invocations.oracleResult(true) }
            )

            XCTAssertTrue(
                adapter.isPackage(descriptor: descriptor, expectedIdentity: identity),
                "\(reason)"
            )
            XCTAssertEqual(invocations.counts().accelerator, 1, "\(reason)")
            XCTAssertEqual(invocations.counts().oracle, 1, "\(reason)")
            let snapshot = measurements.snapshot()
            XCTAssertEqual(snapshot.callCount, 1, "\(reason)")
            XCTAssertEqual(snapshot.positiveCount, 1, "\(reason)")
            XCTAssertEqual(snapshot.fallbackCount, 1, "\(reason)")
        }
    }

    func testPackageClassificationDefiniteIdentityMismatchFallsBackToOracle() throws {
        let descriptor = open(fixtureURL.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        XCTAssertGreaterThanOrEqual(descriptor, 0)
        defer { close(descriptor) }
        var status = stat()
        XCTAssertEqual(fstat(descriptor, &status), 0)
        let identity = MacMetadataAdapter().identity(from: status)
        let mismatchedIdentity = FileIdentity(
            device: identity.device,
            object: identity.object &+ 1
        )
        let invocations = PackageClassificationInvocationState()
        let measurements = PackageClassificationMeasurementRecorder()
        let adapter = MacMetadataAdapter(
            packageClassificationMeasurements: measurements,
            packageClassificationAccelerator: { _, _ in
                invocations.recordAcceleratorCall()
                return .package(mismatchedIdentity)
            },
            packageClassificationOracle: { _ in invocations.oracleResult(false) }
        )

        XCTAssertFalse(adapter.isPackage(descriptor: descriptor, expectedIdentity: identity))
        XCTAssertEqual(invocations.counts().accelerator, 1)
        XCTAssertEqual(invocations.counts().oracle, 1)
        XCTAssertEqual(measurements.snapshot().fallbackCount, 1)
    }

    func testPackageClassificationMissingEvidenceAndOracleOnlyModeForceFallback() throws {
        let descriptor = open(fixtureURL.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        XCTAssertGreaterThanOrEqual(descriptor, 0)
        defer { close(descriptor) }

        for (strategy, suppliedDescriptor, suppliedIdentity) in [
            (MacMetadataAdapter.PackageClassificationStrategy.automatic, nil, nil),
            (.automatic, Optional(descriptor), nil),
            (.foundationOracleOnly, Optional(descriptor), Optional(FileIdentity(device: 1, object: 2))),
        ] {
            let invocations = PackageClassificationInvocationState()
            let measurements = PackageClassificationMeasurementRecorder()
            let adapter = MacMetadataAdapter(
                packageClassificationStrategy: strategy,
                packageClassificationMeasurements: measurements,
                packageClassificationAccelerator: { _, _ in
                    invocations.recordAcceleratorCall()
                    return .package(FileIdentity(device: 1, object: 2))
                },
                packageClassificationOracle: { _ in invocations.oracleResult(false) }
            )

            XCTAssertFalse(adapter.isPackage(
                descriptor: suppliedDescriptor,
                expectedIdentity: suppliedIdentity
            ))
            XCTAssertEqual(invocations.counts().accelerator, 0)
            XCTAssertEqual(invocations.counts().oracle, 1)
            XCTAssertEqual(measurements.snapshot().fallbackCount, 1)
        }
    }

    func testPackageClassificationAutomaticAndOracleStrategiesAreExactlyEquivalent() throws {
        let directoryNames = [
            "Ordinary",
            "ordinary.with.dots",
            ".hidden-directory",
            "LooksLike.app.backup",
            "Application.app",
            "Uppercase.APP",
            "Café.app",
            "应用.app",
            "Standard.bundle",
            "Standard.framework",
            "Standard.plugin",
            "MetadataMarked",
            "SharedTarget",
            "Inaccessible",
        ]
        for name in directoryNames {
            try FileManager.default.createDirectory(
                at: fixtureURL.appendingPathComponent(name, isDirectory: true),
                withIntermediateDirectories: false
            )
        }
        for name in ["Standard.bundle", "Standard.plugin"] {
            try writeBundleInfo(
                packageType: "BNDL",
                at: fixtureURL.appendingPathComponent(name, isDirectory: true)
                    .appendingPathComponent("Contents/Info.plist")
            )
        }
        try writeBundleInfo(
            packageType: "FMWK",
            at: fixtureURL.appendingPathComponent("Standard.framework", isDirectory: true)
                .appendingPathComponent("Versions/A/Resources/Info.plist")
        )
        try markAsFinderBundle(fixtureURL.appendingPathComponent("MetadataMarked"))
        XCTAssertEqual(symlink(
            "Application.app",
            fixtureURL.appendingPathComponent("application-link").path
        ), 0)
        XCTAssertEqual(symlink(
            "SharedTarget",
            fixtureURL.appendingPathComponent("shared-link-a").path
        ), 0)
        XCTAssertEqual(symlink(
            "SharedTarget",
            fixtureURL.appendingPathComponent("shared-link-b").path
        ), 0)
        let inaccessible = fixtureURL.appendingPathComponent("Inaccessible")
        XCTAssertEqual(chmod(inaccessible.path, 0), 0)
        defer { _ = chmod(inaccessible.path, S_IRWXU) }

        let automaticAdapter = MacMetadataAdapter(packageClassificationStrategy: .automatic)
        let oracleAdapter = MacMetadataAdapter(packageClassificationStrategy: .foundationOracleOnly)
        let automaticRoot = try automaticAdapter.resolveRoot(atPath: fixtureURL.path)
        let oracleRoot = try oracleAdapter.resolveRoot(atPath: fixtureURL.path)
        XCTAssertEqual(automaticRoot.metadata, oracleRoot.metadata)

        let automaticResult = try automaticAdapter.enumerate(
            automaticRoot.directory,
            linkPolicy: .followWithinRoot
        )
        let oracleResult = try oracleAdapter.enumerate(
            oracleRoot.directory,
            linkPolicy: .followWithinRoot
        )
        XCTAssertEqual(automaticResult.issues, oracleResult.issues)
        let automatic = Dictionary(uniqueKeysWithValues:
            automaticResult.entries.map { ($0.displayName, $0) }
        )
        let oracle = Dictionary(uniqueKeysWithValues:
            oracleResult.entries.map { ($0.displayName, $0) }
        )
        XCTAssertEqual(Set(automatic.keys), Set(oracle.keys))
        for name in automatic.keys.sorted() {
            assertEntry(try XCTUnwrap(automatic[name]), equals: try XCTUnwrap(oracle[name]), name: name)
        }

        for name in directoryNames where name != "Inaccessible" {
            let expected = try fixtureURL.appendingPathComponent(name)
                .resourceValues(forKeys: [.isPackageKey]).isPackage == true
            let entry = try XCTUnwrap(automatic[name])
            XCTAssertEqual(entry.kind == .packageDirectory, expected, name)
            XCTAssertEqual(entry.flags.contains(.package), expected, name)
        }
        XCTAssertEqual(automatic["Application.app"]?.kind, .packageDirectory)
        XCTAssertEqual(automatic["Uppercase.APP"]?.kind, .packageDirectory)
        XCTAssertEqual(automatic["Café.app"]?.kind, .packageDirectory)
        XCTAssertEqual(automatic["应用.app"]?.kind, .packageDirectory)
        XCTAssertEqual(automatic["MetadataMarked"]?.kind, .packageDirectory)
        XCTAssertEqual(automatic["LooksLike.app.backup"]?.kind, .directory)
        XCTAssertEqual(automatic["application-link"]?.kind, .symbolicLink)
        XCTAssertFalse(automatic["application-link"]?.flags.contains(.package) == true)
        XCTAssertTrue(automatic["Inaccessible"]?.issues.contains(.permissionDenied) == true)
        XCTAssertNil(automatic["Inaccessible"]?.directory)
        XCTAssertEqual(
            automatic["shared-link-a"]?.directory?.identity,
            automatic["shared-link-b"]?.directory?.identity
        )
    }

    func testProductionPackageClassificationMatchesFoundationAndLeavesOnlyUndecidedFoldersToIt() throws {
        let names = ["Plain", "First.app", "Second.app", "en.lproj", "Marked", ".hidden", "trailing."]
        for name in names {
            try FileManager.default.createDirectory(
                at: fixtureURL.appendingPathComponent(name, isDirectory: true),
                withIntermediateDirectories: false
            )
        }
        try markAsFinderBundle(fixtureURL.appendingPathComponent("Marked"))
        let measurements = PackageClassificationMeasurementRecorder()
        let adapter = MacMetadataAdapter(packageClassificationMeasurements: measurements)

        let root = try adapter.resolveRoot(atPath: fixtureURL.path)
        let entries = try adapter.enumerate(root.directory).entries

        for name in names {
            let expected = try fixtureURL.appendingPathComponent(name)
                .resourceValues(forKeys: [.isPackageKey]).isPackage == true
            XCTAssertEqual(entries.first { $0.displayName == name }?.kind == .packageDirectory, expected, name)
        }
        XCTAssertEqual(entries.first { $0.displayName == "Marked" }?.kind, .packageDirectory)
        XCTAssertEqual(entries.first { $0.displayName == "Second.app" }?.kind, .packageDirectory)
        XCTAssertEqual(entries.first { $0.displayName == "en.lproj" }?.kind, .directory)
        // The root and the seven folders; only the bundle bit and the names
        // that start or end with "." are left to Foundation.
        let snapshot = measurements.snapshot()
        XCTAssertEqual(snapshot.callCount, 8)
        XCTAssertEqual(snapshot.fallbackCount, 3)
    }

    func testSupplementalInstalledApplicationCorpusMatchesFoundationOracle() throws {
        let candidateRoots = [
            URL(fileURLWithPath: "/Applications", isDirectory: true),
            URL(fileURLWithPath: "/System/Applications", isDirectory: true),
            FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Applications", isDirectory: true),
        ].filter { FileManager.default.fileExists(atPath: $0.path) }
        guard !candidateRoots.isEmpty else {
            throw XCTSkip("no installed application corpus is available")
        }
        // Each folder's own identity, so the classifier answers before any
        // fallback to Foundation.
        let measurements = PackageClassificationMeasurementRecorder()
        let automatic = MacMetadataAdapter(packageClassificationMeasurements: measurements)
        let oracle = MacMetadataAdapter(packageClassificationStrategy: .foundationOracleOnly)
        var inspected = 0
        var positives = 0
        var mismatches: [String] = []
        let limit = 4_096

        func inspect(_ url: URL) {
            let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values?.isDirectory == true, values?.isSymbolicLink != true else { return }
            let descriptor = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
            guard descriptor >= 0 else { return }
            defer { close(descriptor) }
            guard let status = try? automatic.fileStatus(descriptor: descriptor) else { return }
            let automaticResult = automatic.isPackage(
                descriptor: descriptor,
                expectedIdentity: automatic.identity(from: status)
            )
            let oracleResult = oracle.foundationPackageOracle(descriptor: descriptor)
            inspected += 1
            if oracleResult { positives += 1 }
            if automaticResult != oracleResult, mismatches.count < 20 {
                mismatches.append(url.path)
            }
        }

        // An equal share of the limit per application, so the sample spans the
        // installed applications rather than the first one's tree.
        let applications = candidateRoots.flatMap { root in
            ((try? FileManager.default.contentsOfDirectory(
                at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
            )) ?? []).sorted { $0.path < $1.path }
        }
        let share = max(1, limit / max(1, applications.count))
        var sampledApplications = 0
        for application in applications {
            let before = inspected
            inspect(application)
            if let enumerator = FileManager.default.enumerator(
                at: application,
                includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                options: [.skipsHiddenFiles],
                errorHandler: { _, _ in true }
            ) {
                for case let url as URL in enumerator {
                    if inspected - before >= share { break }
                    inspect(url)
                }
            }
            if inspected > before { sampledApplications += 1 }
        }

        XCTAssertGreaterThan(inspected, 0)
        if applications.count > 1 {
            XCTAssertGreaterThan(sampledApplications, 1, "the sample stayed in one application")
        }
        XCTAssertGreaterThan(positives, 0, "no package among the sampled folders")
        // Without the identities every folder falls back, and Foundation is
        // compared with itself.
        let fallbacks = measurements.snapshot().fallbackCount
        XCTAssertLessThan(fallbacks, UInt64(inspected), "the classifier answered no folder")
        XCTAssertTrue(mismatches.isEmpty, "classification mismatches: \(mismatches)")
        print("supplemental package corpus: applications=\(sampledApplications) inspected=\(inspected) positives=\(positives) fallbacks=\(fallbacks) mismatches=\(mismatches.count)")
    }

    func testSupplementalPackageOracleMatchesAcrossFirmlinkAndMountNamespaces() throws {
        let paths = [
            "/Users",
            "/System/Volumes/Data/Users",
            "/System/Volumes/Preboot",
        ].filter { FileManager.default.fileExists(atPath: $0) }
        guard paths.count >= 2 else {
            throw XCTSkip("startup firmlink and mounted-volume namespaces are unavailable")
        }
        let automatic = MacMetadataAdapter(packageClassificationStrategy: .automatic)
        let oracle = MacMetadataAdapter(packageClassificationStrategy: .foundationOracleOnly)
        for path in paths {
            let descriptor = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
            guard descriptor >= 0 else { continue }
            defer { close(descriptor) }
            XCTAssertEqual(
                automatic.isPackage(
                    descriptor: descriptor,
                    expectedIdentity: automatic.identity(from: try automatic.fileStatus(descriptor: descriptor))
                ),
                oracle.foundationPackageOracle(descriptor: descriptor),
                path
            )
        }
    }

    func testBulkAtomicAndEstablishedEnumerationPathsAreEquivalent() throws {
        let ordinary = fixtureURL.appendingPathComponent("ordinary.bin")
        XCTAssertTrue(FileManager.default.createFile(
            atPath: ordinary.path,
            contents: Data(repeating: 7, count: 4_097)
        ))
        try FileManager.default.linkItem(
            at: ordinary,
            to: fixtureURL.appendingPathComponent("ordinary-link.bin")
        )
        try FileManager.default.createDirectory(
            at: fixtureURL.appendingPathComponent("Folder", isDirectory: true),
            withIntermediateDirectories: false
        )
        try FileManager.default.createDirectory(
            at: fixtureURL.appendingPathComponent("Fixture.app", isDirectory: true),
            withIntermediateDirectories: false
        )
        XCTAssertEqual(symlink("Folder", fixtureURL.appendingPathComponent("folder-link").path), 0)
        XCTAssertEqual(mkfifo(fixtureURL.appendingPathComponent("pipe").path, 0o600), 0)

        let atomicAdapter = MacMetadataAdapter()
        let establishedAdapter = MacMetadataAdapter(
            directoryEnumerationStrategy: .establishedOnly,
            entryMetadataStrategy: .establishedOnly
        )
        let atomicRoot = try atomicAdapter.resolveRoot(atPath: fixtureURL.path)
        let establishedRoot = try establishedAdapter.resolveRoot(atPath: fixtureURL.path)
        let atomic = Dictionary(uniqueKeysWithValues:
            try atomicAdapter.enumerate(atomicRoot.directory).entries.map { ($0.displayName, $0) }
        )
        let established = Dictionary(uniqueKeysWithValues:
            try establishedAdapter.enumerate(establishedRoot.directory).entries.map { ($0.displayName, $0) }
        )

        XCTAssertEqual(Set(atomic.keys), Set(established.keys))
        let linked = try hardLinkIdentity(at: ordinary)
        for name in ["ordinary.bin", "ordinary-link.bin"] {
            XCTAssertEqual(atomic[name]?.storageIdentity, linked, name)
            XCTAssertEqual(established[name]?.storageIdentity, linked, name)
        }
        for name in atomic.keys {
            let lhs = try XCTUnwrap(atomic[name])
            let rhs = try XCTUnwrap(established[name])
            XCTAssertEqual(lhs.comparisonName, rhs.comparisonName, name)
            XCTAssertEqual(lhs.kind, rhs.kind, name)
            XCTAssertEqual(lhs.reportedBytes, rhs.reportedBytes, name)
            XCTAssertEqual(lhs.storageIdentity, rhs.storageIdentity, name)
            XCTAssertEqual(lhs.inspectionIdentity, rhs.inspectionIdentity, name)
            XCTAssertEqual(lhs.flags, rhs.flags, name)
            XCTAssertEqual(lhs.issues, rhs.issues, name)
            XCTAssertEqual(lhs.directory != nil, rhs.directory != nil, name)
        }
    }

    /// A listing reads the clock around each entry and bulk call, to split its
    /// time into enumeration and metadata, only for a reader of the split: the
    /// app's DEBUG log, which asks with `splitsStageTimings`, or the
    /// profilers' attribution. Without either, on both listing paths, its
    /// metadata time is zero. Either way it does not time itself:
    /// its enumeration time is zero, and a scan that measures its stages
    /// times it.
    func testListingSplitsItsTimeAroundEachEntryOnlyWhenAsked() throws {
        for index in 0..<8 {
            XCTAssertTrue(FileManager.default.createFile(
                atPath: fixtureURL.appendingPathComponent("file-\(index)").path,
                contents: Data([1])
            ))
        }
        let strategies: [MacMetadataAdapter.DirectoryEnumerationStrategy] = [
            .bulkWithEstablishedFallback, .establishedOnly,
        ]
        for strategy in strategies {
            let adapters: [(adapter: MacMetadataAdapter, splits: Bool)] = [
                (MacMetadataAdapter(directoryEnumerationStrategy: strategy), false),
                (MacMetadataAdapter(directoryEnumerationStrategy: strategy, splitsStageTimings: true), true),
                (MacMetadataAdapter(
                    directoryEnumerationStrategy: strategy,
                    scannerAttribution: MacScannerAttribution()
                ), true),
            ]
            for (adapter, splits) in adapters {
                let root = try adapter.resolveRoot(atPath: fixtureURL.path)
                let listed = try adapter.enumerate(root.directory)
                XCTAssertEqual(listed.entries.count, 8, "\(strategy)")
                XCTAssertEqual(listed.stageTimings.directoryEnumeration, .zero, "\(strategy)")
                if splits {
                    XCTAssertGreaterThan(listed.stageTimings.adapterMetadata, .zero, "\(strategy)")
                } else {
                    XCTAssertEqual(listed.stageTimings.adapterMetadata, .zero, "\(strategy)")
                }
            }
        }
    }

    /// A scan that measures its stages times each listing, which reports only
    /// the metadata time it split out; one that doesn't reports no listing
    /// time.
    func testScanTimesItsListingsOnlyWhenAsked() async throws {
        let child = fixtureURL.appendingPathComponent("child", isDirectory: true)
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: false)
        XCTAssertTrue(FileManager.default.createFile(
            atPath: child.appendingPathComponent("file").path,
            contents: Data([1])
        ))
        for measures in [false, true] {
            let service = ScanService()
            let handle = try await service.startScan(ScanRequest(
                root: MacMetadataAdapter().scanRootToken(atPath: fixtureURL.path),
                progress: ProgressPolicy(emitsChangeNotices: false),
                measuresStageTimings: measures
            ))
            var stages: ScanStageTimings?
            for await event in handle.events {
                if case let .finished(value) = event { stages = value.stageTimings }
                if event.isTraversalTerminal { break }
            }
            let finished = try XCTUnwrap(stages, "the scan did not finish, measures \(measures)")
            XCTAssertEqual(finished.enumeratedDirectories, 2, "measures \(measures)")
            XCTAssertEqual(finished.adapterMetadata, .zero, "measures \(measures)")
            if measures {
                XCTAssertGreaterThan(finished.directoryEnumeration, .zero)
            } else {
                XCTAssertEqual(finished.directoryEnumeration, .zero)
            }
            let summary = try await service.summary(handle.id)
            XCTAssertEqual(summary.nodeCount, 3, "measures \(measures)")
        }
    }

    func testFinderInfoBulkMeasurementPreservesEntriesAndMeasuresCoverage() throws {
        for name in ["Ordinary", "Application.app", "MetadataMarked"] {
            try FileManager.default.createDirectory(
                at: fixtureURL.appendingPathComponent(name, isDirectory: true),
                withIntermediateDirectories: false
            )
        }
        try markAsFinderBundle(fixtureURL.appendingPathComponent("MetadataMarked"))
        XCTAssertTrue(FileManager.default.createFile(
            atPath: fixtureURL.appendingPathComponent("file.bin").path,
            contents: Data([1])
        ))
        let controlMeasurements = FinderInfoBulkMeasurementRecorder()
        let finderMeasurements = FinderInfoBulkMeasurementRecorder()
        let controlAdapter = MacMetadataAdapter(
            finderInfoBulkMeasurements: controlMeasurements
        )
        let finderAdapter = MacMetadataAdapter(
            includeFinderInfoInBulkRecords: true,
            finderInfoBulkMeasurements: finderMeasurements
        )
        let controlRoot = try controlAdapter.resolveRoot(atPath: fixtureURL.path)
        let finderRoot = try finderAdapter.resolveRoot(atPath: fixtureURL.path)
        let controlEntries = Dictionary(uniqueKeysWithValues:
            try controlAdapter.enumerate(controlRoot.directory).entries.map { ($0.displayName, $0) }
        )
        let finderEntries = Dictionary(uniqueKeysWithValues:
            try finderAdapter.enumerate(finderRoot.directory).entries.map { ($0.displayName, $0) }
        )

        XCTAssertEqual(Set(controlEntries.keys), Set(finderEntries.keys))
        for name in controlEntries.keys {
            assertEntry(
                try XCTUnwrap(controlEntries[name]),
                equals: try XCTUnwrap(finderEntries[name]),
                name: name
            )
        }
        let control = controlMeasurements.snapshot()
        let finder = finderMeasurements.snapshot()
        XCTAssertEqual(control.completedDirectories, 1)
        XCTAssertEqual(finder.completedDirectories, 1)
        XCTAssertEqual(control.records, 4)
        XCTAssertEqual(finder.records, control.records)
        XCTAssertEqual(control.finderInfoRecords, 0)
        XCTAssertEqual(finder.finderInfoRecords, finder.records)
        XCTAssertEqual(finder.directoryRecords, 3)
        XCTAssertEqual(finder.directoryFinderInfoRecords, 3)
        XCTAssertEqual(finder.directoryBundleFlags, 1)
        XCTAssertEqual(finder.oraclePositiveDirectories, 2)
        XCTAssertEqual(finder.bundleFlagTruePositives, 1)
        XCTAssertEqual(finder.bundleFlagFalsePositives, 0)
        XCTAssertEqual(finder.oraclePositivesWithoutBundleFlag, 1)
        XCTAssertEqual(finder.recordBytes - control.recordBytes, finder.records * 32)
    }

    func testScannerAttributionIsAggregateAndBalancesBulkEnumeration() throws {
        try FileManager.default.createDirectory(
            at: fixtureURL.appendingPathComponent("Folder", isDirectory: true),
            withIntermediateDirectories: false
        )
        XCTAssertTrue(FileManager.default.createFile(
            atPath: fixtureURL.appendingPathComponent("file.bin").path,
            contents: Data([1])
        ))
        let measurements = MacScannerAttribution()
        let adapter = MacMetadataAdapter(scannerAttribution: measurements)
        let root = try adapter.resolveRoot(atPath: fixtureURL.path)

        let entries = try adapter.enumerate(root.directory).entries
        let value = measurements.snapshot()

        XCTAssertEqual(entries.count, 2)
        XCTAssertEqual(value.directoryCount, 1)
        XCTAssertEqual(value.bulkAttemptCount, 1)
        XCTAssertEqual(value.bulkCompletedCount, 1)
        XCTAssertEqual(value.bulkFallbackDirectoryCount, 0)
        XCTAssertEqual(value.bulkBufferAllocationCount, 1)
        XCTAssertEqual(value.bulkBufferCheckoutCount, 1)
        XCTAssertEqual(value.peakSimultaneousBulkBufferCheckouts, 1)
        XCTAssertEqual(value.bulkBufferAllocationBytes, 65_536)
        XCTAssertGreaterThanOrEqual(value.bulkCallCount, 2)
        XCTAssertEqual(value.bulkRecordCount, 2)
        XCTAssertGreaterThan(value.bulkRecordBytes, 0)
        XCTAssertEqual(value.inspectionCount, 2)
        XCTAssertEqual(value.rawNameCopyAllocationCount, 2)
        XCTAssertEqual(
            value.rawNameCopyBytes,
            UInt64("Folder".utf8.count + "file.bin".utf8.count)
        )
        XCTAssertGreaterThan(value.clockReadCount, 0)
    }

    func testBulkFailureAfterPartialBatchRestartsWithEstablishedEnumeration() throws {
        let expectedNames = Set((0..<128).map { String(format: "entry-%03d", $0) })
        for name in expectedNames {
            XCTAssertTrue(FileManager.default.createFile(
                atPath: fixtureURL.appendingPathComponent(name).path,
                contents: Data([7])
            ))
        }
        let failure = BulkReaderFailureState()
        let measurements = MacScannerAttribution()
        let adapter = MacMetadataAdapter(scannerAttribution: measurements, bulkAttributeReader: {
            descriptor, list, buffer, bufferSize, options in
            if failure.shouldFail() {
                errno = ENOTSUP
                return -1
            }
            return getattrlistbulk(descriptor, list, buffer, bufferSize, options)
        })
        let root = try adapter.resolveRoot(atPath: fixtureURL.path)
        let enumeration = try adapter.enumerate(root.directory)
        let attribution = measurements.snapshot()

        XCTAssertEqual(Set(enumeration.entries.map(\.displayName)), expectedNames)
        XCTAssertTrue(enumeration.entries.allSatisfy { $0.kind == .regularFile })
        XCTAssertTrue(enumeration.entries.allSatisfy { $0.reportedBytes != nil })
        XCTAssertTrue(enumeration.isComplete)
        XCTAssertEqual(attribution.directoryCount, 1)
        XCTAssertEqual(attribution.bulkFallbackDirectoryCount, 1)
        XCTAssertEqual(attribution.fallbackInspectionCount, UInt64(expectedNames.count))
    }

    func testBulkRecordValuesAreNotShiftedByAnInvalidAttribute() throws {
        let folderURL = fixtureURL.appendingPathComponent("Folder", isDirectory: true)
        try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: false)
        var status = stat()
        XCTAssertEqual(lstat(folderURL.path, &status), 0)
        let deviceID = status.st_dev
        let fileID = UInt64(status.st_ino)
        let batches = BulkReaderFailureState()
        let adapter = MacMetadataAdapter(bulkAttributeReader: {
            _, list, buffer, bufferSize, options in
            // One batch of one record, then the end of the directory.
            if batches.shouldFail() { return 0 }
            let requested = list.pointee
            var reply = SyntheticAttributeReply(
                packsInvalidAttributes: options & UInt64(FSOPT_PACK_INVAL_ATTRS) != 0
            )
            // An entry without an error carries the error slot only when every
            // requested attribute is packed.
            reply.pack(
                reply.packsInvalidAttributes ? UInt32(0) : nil,
                for: ATTR_CMN_ERROR, requested: requested.commonattr, returnedIn: \.commonattr
            )
            let nameReferenceOffset = reply.values.count
            reply.pack(UInt64(0), for: ATTR_CMN_NAME, requested: requested.commonattr, returnedIn: \.commonattr)
            reply.pack(deviceID, for: ATTR_CMN_DEVID, requested: requested.commonattr, returnedIn: \.commonattr)
            reply.pack(VDIR.rawValue, for: ATTR_CMN_OBJTYPE, requested: requested.commonattr, returnedIn: \.commonattr)
            reply.pack(UInt32(0), for: ATTR_CMN_FLAGS, requested: requested.commonattr, returnedIn: \.commonattr)
            reply.pack(fileID, for: ATTR_CMN_FILEID, requested: requested.commonattr, returnedIn: \.commonattr)
            // The filesystem marks the mount status invalid; the allocated
            // size after it is valid.
            reply.pack(UInt32?.none, for: ATTR_DIR_MOUNTSTATUS, requested: requested.dirattr, returnedIn: \.dirattr)
            reply.pack(UInt64(12_288), for: ATTR_DIR_ALLOCSIZE, requested: requested.dirattr, returnedIn: \.dirattr)
            reply.pack(UInt64(0), for: ATTR_CMNEXT_CLONEID, requested: requested.forkattr, returnedIn: \.forkattr)
            reply.pack(UInt64(0), for: ATTR_CMNEXT_EXT_FLAGS, requested: requested.forkattr, returnedIn: \.forkattr)
            reply.pack(UInt32(1), for: ATTR_CMNEXT_CLONE_REFCNT, requested: requested.forkattr, returnedIn: \.forkattr)
            let name = Array("Folder".utf8) + [0]
            let nameReference = attrreference_t(
                attr_dataoffset: Int32(reply.values.count - nameReferenceOffset),
                attr_length: UInt32(name.count)
            )
            withUnsafeBytes(of: nameReference) {
                reply.values.replaceSubrange(nameReferenceOffset..<nameReferenceOffset + $0.count, with: $0)
            }
            let record = reply.bytes(trailing: name)
            precondition(record.count <= bufferSize)
            buffer?.copyMemory(from: record, byteCount: record.count)
            return 1
        })
        let root = try adapter.resolveRoot(atPath: fixtureURL.path)
        let entries = try adapter.enumerate(root.directory).entries

        XCTAssertEqual(entries.map(\.displayName), ["Folder"])
        let entry = try XCTUnwrap(entries.first)
        XCTAssertEqual(entry.kind, .directory)
        XCTAssertEqual(entry.reportedBytes, 12_288)
        XCTAssertEqual(entry.storageIdentity, try hardLinkIdentity(at: folderURL))
        XCTAssertEqual(entry.issues, [])
    }

    func testSingleEntryAttributeValuesAreNotShiftedByAnInvalidAttribute() {
        let adapter = MacMetadataAdapter(attributeReader: {
            _, _, list, buffer, bufferSize, options in
            let requested = list.pointee
            var reply = SyntheticAttributeReply(
                packsInvalidAttributes: options & UInt(FSOPT_PACK_INVAL_ATTRS) != 0
            )
            reply.pack(dev_t(7), for: ATTR_CMN_DEVID, requested: requested.commonattr, returnedIn: \.commonattr)
            // The filesystem marks the file ID invalid; every value after it
            // is valid.
            reply.pack(UInt64?.none, for: ATTR_CMN_FILEID, requested: requested.commonattr, returnedIn: \.commonattr)
            reply.pack(UInt64(8_192), for: ATTR_FILE_ALLOCSIZE, requested: requested.fileattr, returnedIn: \.fileattr)
            reply.pack(UInt64(500), for: ATTR_CMNEXT_CLONEID, requested: requested.forkattr, returnedIn: \.forkattr)
            reply.pack(
                UInt64(EF_SHARES_ALL_BLOCKS),
                for: ATTR_CMNEXT_EXT_FLAGS, requested: requested.forkattr, returnedIn: \.forkattr
            )
            reply.pack(UInt32(3), for: ATTR_CMNEXT_CLONE_REFCNT, requested: requested.forkattr, returnedIn: \.forkattr)
            let bytes = reply.bytes()
            precondition(bytes.count <= bufferSize)
            buffer?.copyMemory(from: bytes, byteCount: bytes.count)
            return 0
        })
        let attributes = "synthetic".withCString { name in
            adapter.extendedAttributes(
                parentDescriptor: AT_FDCWD,
                name: name,
                kind: .regularFile,
                includeCloneMetadata: true
            )
        }

        XCTAssertEqual(attributes.deviceID, 7)
        XCTAssertNil(attributes.fileID)
        XCTAssertEqual(attributes.allocatedBytes, 8_192)
        XCTAssertEqual(attributes.cloneID, 500)
        XCTAssertTrue(attributes.sharesAllBlocks)
        XCTAssertEqual(attributes.cloneReferenceCount, 3)
    }

    func testFallbackEnumerationReadsDenseVariableLengthDirectoryRecordsSafely() throws {
        let expectedNames = Set((0..<128).map { String(format: "entry-%03d", $0) })
        for name in expectedNames {
            XCTAssertTrue(FileManager.default.createFile(
                atPath: fixtureURL.appendingPathComponent(name).path,
                contents: Data()
            ))
        }

        let adapter = MacMetadataAdapter()
        let root = try adapter.resolveRoot(atPath: fixtureURL.path)
        let names = Set(try adapter.enumerate(root.directory).entries.map(\.displayName))

        XCTAssertEqual(names, expectedNames)
    }

    func testDiscoveredDirectoriesReleaseDescriptorsAndReopenWhenScheduled() throws {
        let expectedNames = Set((0..<512).map { String(format: "directory-%03d", $0) })
        for name in expectedNames {
            try FileManager.default.createDirectory(
                at: fixtureURL.appendingPathComponent(name),
                withIntermediateDirectories: false
            )
        }

        let adapter = MacMetadataAdapter()
        let root = try adapter.resolveRoot(atPath: fixtureURL.path)
        let result = try adapter.enumerate(root.directory)
        let directories = try result.entries.map { try XCTUnwrap($0.directory) }

        XCTAssertEqual(Set(result.entries.map(\.displayName)), expectedNames)
        XCTAssertTrue(directories.allSatisfy { !$0.hasRetainedDescriptor })
        XCTAssertTrue(root.directory.hasRetainedDescriptor)
        XCTAssertTrue(try adapter.enumerate(try XCTUnwrap(directories.first)).entries.isEmpty)
    }

    func testNestedDirectoryReopensFromOneRootRelativePath() throws {
        let nested = fixtureURL
            .appendingPathComponent("first", isDirectory: true)
            .appendingPathComponent("second", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        XCTAssertTrue(FileManager.default.createFile(
            atPath: nested.appendingPathComponent("payload").path,
            contents: Data([1])
        ))

        let adapter = MacMetadataAdapter()
        let root = try adapter.resolveRoot(atPath: fixtureURL.path)
        let first = try XCTUnwrap(
            adapter.enumerate(root.directory).entries.first { $0.displayName == "first" }?.directory
        )
        let second = try XCTUnwrap(
            adapter.enumerate(first).entries.first { $0.displayName == "second" }?.directory
        )
        let names = try adapter.enumerate(second).entries.map(\.displayName)

        XCTAssertEqual(names, ["payload"])
        XCTAssertFalse(first.hasRetainedDescriptor)
        XCTAssertFalse(second.hasRetainedDescriptor)
    }

    func testSinglePathReopenFailureFallsBackToComponentWalk() throws {
        let nested = fixtureURL
            .appendingPathComponent("first", isDirectory: true)
            .appendingPathComponent("second", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)

        let adapter = MacMetadataAdapter()
        let root = try adapter.resolveRoot(atPath: fixtureURL.path)
        let first = try XCTUnwrap(
            adapter.enumerate(root.directory).entries.first { $0.displayName == "first" }?.directory
        )
        let second = try XCTUnwrap(
            adapter.enumerate(first).entries.first { $0.displayName == "second" }?.directory
        )
        var attemptedRoot: Int32?
        var attemptedPath: [UInt8]?
        let descriptor = try adapter.reopen(second) { rootDescriptor, relativePath in
            attemptedRoot = rootDescriptor
            attemptedPath = relativePath
            errno = ENOTSUP
            return -1
        }
        defer { close(descriptor) }

        var status = stat()
        XCTAssertEqual(fstat(descriptor, &status), 0)
        XCTAssertEqual(adapter.identity(from: status), second.identity)
        XCTAssertEqual(attemptedRoot, root.directory.rootLease.descriptor)
        XCTAssertEqual(attemptedPath, Array("first/second".utf8))
    }

    func testReopenCannotEscapeThroughReplacedAncestorSymlink() throws {
        let ancestor = fixtureURL.appendingPathComponent("ancestor", isDirectory: true)
        let target = ancestor.appendingPathComponent("target", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        let outside = FileManager.default.temporaryDirectory
            .appendingPathComponent("DiskitMacAdapterOutside-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: outside) }

        let adapter = MacMetadataAdapter()
        let root = try adapter.resolveRoot(atPath: fixtureURL.path)
        let ancestorHandle = try XCTUnwrap(
            adapter.enumerate(root.directory).entries.first { $0.displayName == "ancestor" }?.directory
        )
        let targetHandle = try XCTUnwrap(
            adapter.enumerate(ancestorHandle).entries.first { $0.displayName == "target" }?.directory
        )

        try FileManager.default.removeItem(at: ancestor)
        XCTAssertEqual(symlink(outside.path, ancestor.path), 0)
        XCTAssertThrowsError(try adapter.enumerate(targetHandle))
    }

    /// Creates `parent/chain/d/…/d`, `depth` folders below `chain`, with
    /// `payload` in the last, descriptor-relative so PATH_MAX doesn't bound it.
    private func makeDeepChain(in parent: URL, depth: Int) throws {
        var current = open(parent.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(current, 0)
        defer { close(current) }
        for name in ["chain"] + Array(repeating: "d", count: depth) {
            XCTAssertEqual(mkdirat(current, name, 0o755), 0)
            let next = openat(current, name, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            XCTAssertGreaterThanOrEqual(next, 0)
            close(current)
            current = next
        }
        let payload = openat(current, "payload", O_WRONLY | O_CREAT | O_CLOEXEC, 0o644)
        XCTAssertGreaterThanOrEqual(payload, 0)
        close(payload)
    }

    /// Path-based removal fails past PATH_MAX, so cut `parent/chain` into
    /// pieces at most 256 levels deep, moved beside it, before teardown.
    private func cutDeepChain(in parent: URL) {
        let parentDescriptor = open(parent.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard parentDescriptor >= 0 else { return }
        defer { close(parentDescriptor) }
        var current = openat(parentDescriptor, "chain", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        var level = 0
        while current >= 0 {
            level += 1
            if level.isMultiple(of: 256) {
                let piece = "piece-\(level)"
                guard renameat(current, "d", parentDescriptor, piece) == 0 else { break }
                close(current)
                current = openat(parentDescriptor, piece, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                continue
            }
            let next = openat(current, "d", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            close(current)
            current = next
        }
        if current >= 0 { close(current) }
    }

    private func deepChainHandles(
        _ adapter: MacMetadataAdapter,
        depth: Int
    ) throws -> [MacDirectoryHandle] {
        let root = try adapter.resolveRoot(atPath: fixtureURL.path)
        var handles = [try XCTUnwrap(
            adapter.enumerate(root.directory).entries.first { $0.displayName == "chain" }?.directory
        )]
        for _ in 0..<depth {
            handles.append(try XCTUnwrap(
                adapter.enumerate(handles[handles.count - 1]).entries.first { $0.displayName == "d" }?.directory
            ))
        }
        return handles
    }

    func testOverlongReopenOpensInSegmentsBeneathTheRoot() async throws {
        // 600 levels: "chain/d/…/d" is 1,205 bytes, past one open's PATH_MAX.
        let depth = 600
        try makeDeepChain(in: fixtureURL, depth: depth)
        defer { cutDeepChain(in: fixtureURL) }

        let adapter = MacMetadataAdapter()
        let bottom = try XCTUnwrap(deepChainHandles(adapter, depth: depth).last)
        XCTAssertGreaterThan(
            bottom.relativeComponents.reduce(-1) { $0 + $1.count + 1 },
            Int(MAXPATHLEN)
        )
        XCTAssertEqual(try adapter.enumerate(bottom).entries.map(\.displayName), ["payload"])

        let descriptor = try XCTUnwrap(adapter.reopenInSegments(bottom))
        defer { close(descriptor) }
        var status = stat()
        XCTAssertEqual(fstat(descriptor, &status), 0)
        XCTAssertEqual(adapter.identity(from: status), bottom.identity)

        let (service, handle) = try await completedScan()
        let summary = try await service.summary(handle.id)
        XCTAssertEqual(summary.nodeCount, depth + 3)
        XCTAssertEqual(summary.root.completeness, .complete)
    }

    func testSegmentedReopenCannotEscapeThroughReplacedAncestorSymlink() throws {
        let depth = 600
        try makeDeepChain(in: fixtureURL, depth: depth)
        defer { cutDeepChain(in: fixtureURL) }
        let adapter = MacMetadataAdapter()
        let bottom = try XCTUnwrap(deepChainHandles(adapter, depth: depth).last)

        // Replace the folder at level 590 with a link to an outside copy of
        // the chain's last ten levels, so following it would reach a folder.
        let outside = FileManager.default.temporaryDirectory
            .appendingPathComponent("DiskitMacAdapterOutside-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: (0..<10).reduce(outside) { url, _ in url.appendingPathComponent("d", isDirectory: true) },
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: outside) }
        var level589 = open(fixtureURL.appendingPathComponent("chain").path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        for _ in 0..<589 {
            let next = openat(level589, "d", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            close(level589)
            level589 = next
        }
        XCTAssertGreaterThanOrEqual(level589, 0)
        defer { close(level589) }
        let fixture = open(fixtureURL.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        defer { close(fixture) }
        XCTAssertEqual(renameat(level589, "d", fixture, "moved"), 0)
        XCTAssertEqual(symlinkat(outside.path, level589, "d"), 0)

        XCTAssertNil(adapter.reopenInSegments(bottom))
        XCTAssertThrowsError(try adapter.enumerate(bottom))
    }

    func testNativeAttributePathReturnsAllocationAndFileIdentity() throws {
        let fileName = "attributes.bin"
        let fileURL = fixtureURL.appendingPathComponent(fileName)
        XCTAssertTrue(FileManager.default.createFile(
            atPath: fileURL.path,
            contents: Data(repeating: 3, count: 8_193)
        ))
        let adapter = MacMetadataAdapter()
        let root = try adapter.resolveRoot(atPath: fixtureURL.path)
        let attributes = fileName.withCString { name in
            adapter.extendedAttributes(
                parentDescriptor: root.directory.descriptor,
                name: name,
                kind: .regularFile,
                includeCloneMetadata: root.metadata.cloneMappingSupported,
                includeLogicalSize: true
            )
        }

        var status = stat()
        XCTAssertEqual(lstat(fileURL.path, &status), 0)
        XCTAssertEqual(attributes.deviceID.map(unsignedDeviceID), unsignedDeviceID(status.st_dev))
        XCTAssertNotNil(attributes.fileID)
        XCTAssertEqual(attributes.fileID, UInt64(status.st_ino))
        XCTAssertNotNil(attributes.allocatedBytes)
        XCTAssertEqual(attributes.logicalBytes, 8_193)
    }

    func testCloneEvidenceUsesProductionCapabilityAndIdentityGates() throws {
        let name = "independent.bin"
        XCTAssertTrue(FileManager.default.createFile(
            atPath: fixtureURL.appendingPathComponent(name).path,
            contents: Data(repeating: 4, count: 4_097)
        ))
        let adapter = MacMetadataAdapter()
        let root = try adapter.resolveRoot(atPath: fixtureURL.path)
        let evidence = try adapter.cloneEvidence(forEntryNamed: name, in: root)

        XCTAssertEqual(evidence.cloneMappingSupported, root.metadata.cloneMappingSupported)
        XCTAssertNotNil(evidence.objectID)
        XCTAssertNotNil(evidence.allocatedBytes)
        XCTAssertNil(evidence.storageIdentity)
    }

    func testHardLinksUseOneScopedObjectIdentityButKeepBothEntries() throws {
        let first = fixtureURL.appendingPathComponent("b")
        let second = fixtureURL.appendingPathComponent("a")
        XCTAssertTrue(FileManager.default.createFile(atPath: first.path, contents: Data(repeating: 1, count: 32)))
        try FileManager.default.linkItem(at: first, to: second)

        let adapter = MacMetadataAdapter()
        let root = try adapter.resolveRoot(atPath: fixtureURL.path)
        let entries = try adapter.enumerate(root.directory).entries
        guard entries.count == 2 else { return XCTFail("expected 2 entries, found \(entries.count)") }
        let expected = try hardLinkIdentity(at: first)
        XCTAssertEqual(try XCTUnwrap(entries[0].storageIdentity), expected)
        XCTAssertEqual(try XCTUnwrap(entries[1].storageIdentity), expected)
        XCTAssertNotEqual(entries[0].displayName, entries[1].displayName)
    }

    func testLinkPoliciesDoNotFollowByDefaultAndFollowOnlyBeneathRoot() throws {
        let target = fixtureURL.appendingPathComponent("target", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        let inRootLink = fixtureURL.appendingPathComponent("inside-link")
        let outsideLink = fixtureURL.appendingPathComponent("outside-link")
        let brokenLink = fixtureURL.appendingPathComponent("broken-link")
        XCTAssertEqual(symlink("target", inRootLink.path), 0)
        XCTAssertEqual(symlink("/", outsideLink.path), 0)
        XCTAssertEqual(symlink("missing", brokenLink.path), 0)

        let adapter = MacMetadataAdapter()
        let root = try adapter.resolveRoot(atPath: fixtureURL.path)
        let safeEntries = try adapter.enumerate(root.directory).entries
        XCTAssertTrue(safeEntries.filter { $0.kind == .symbolicLink }.allSatisfy { $0.directory == nil })

        let followed = try adapter.enumerate(root.directory, linkPolicy: .followWithinRoot).entries
        let entries = Dictionary(uniqueKeysWithValues: followed.map { ($0.displayName, $0) })
        let names = followed.map(\.displayName)
        XCTAssertNotNil(entries["inside-link"]?.directory, "names=\(names), \(String(describing: entries["inside-link"]?.issues))")
        XCTAssertTrue(entries["inside-link"]?.flags.contains(.followedSymbolicLink) == true, "\(String(describing: entries["inside-link"]?.issues))")
        XCTAssertTrue(entries["outside-link"]?.issues.contains(.targetOutsideRoot) == true, "\(String(describing: entries["outside-link"]?.issues))")
        XCTAssertTrue(entries["broken-link"]?.issues.contains(.brokenSymbolicLink) == true, "\(String(describing: entries["broken-link"]?.issues))")
    }

    func testFollowedLinkToFileIsALeafWithoutAnError() throws {
        let target = fixtureURL.appendingPathComponent("target-file")
        XCTAssertTrue(FileManager.default.createFile(atPath: target.path, contents: Data([1])))
        XCTAssertEqual(symlink("target-file", fixtureURL.appendingPathComponent("file-link").path), 0)

        let adapter = MacMetadataAdapter()
        let root = try adapter.resolveRoot(atPath: fixtureURL.path)
        let link = try XCTUnwrap(
            adapter.enumerate(root.directory, linkPolicy: .followWithinRoot).entries
                .first { $0.displayName == "file-link" }
        )
        XCTAssertEqual(link.kind, .symbolicLink)
        XCTAssertNil(link.directory)
        XCTAssertTrue(link.issues.isEmpty)
        XCTAssertTrue(link.flags.contains(.followedSymbolicLink))
    }

    func testCloneIdentityRequiresEveryCorrectnessGate() {
        let adapter = MacMetadataAdapter()
        let scope = VolumeScopeID(low: 9)
        let expectedClone = StorageIdentity.fullClone(StorageObjectKey(scope: scope, object: 44))
        let expectedHardLink = StorageIdentity.hardLink(StorageObjectKey(scope: scope, object: 12))

        XCTAssertEqual(adapter.resolveStorageIdentity(
            scope: scope,
            objectID: 12,
            cloneMappingSupported: true,
            cloneID: 44,
            cloneReferenceCount: 2,
            sharesAllBlocks: true,
            hardLinkRequired: true
        ), expectedClone)
        XCTAssertEqual(adapter.resolveStorageIdentity(
            scope: scope,
            objectID: 12,
            cloneMappingSupported: false,
            cloneID: 44,
            cloneReferenceCount: 2,
            sharesAllBlocks: true,
            hardLinkRequired: true
        ), expectedHardLink)
        XCTAssertEqual(adapter.resolveStorageIdentity(
            scope: scope,
            objectID: 12,
            cloneMappingSupported: true,
            cloneID: 0,
            cloneReferenceCount: 2,
            sharesAllBlocks: true,
            hardLinkRequired: true
        ), expectedHardLink)
        XCTAssertEqual(adapter.resolveStorageIdentity(
            scope: scope,
            objectID: 12,
            cloneMappingSupported: true,
            cloneID: 44,
            cloneReferenceCount: 1,
            sharesAllBlocks: true,
            hardLinkRequired: true
        ), expectedHardLink)
        XCTAssertEqual(adapter.resolveStorageIdentity(
            scope: scope,
            objectID: 12,
            cloneMappingSupported: true,
            cloneID: 44,
            cloneReferenceCount: 2,
            sharesAllBlocks: false,
            hardLinkRequired: true
        ), expectedHardLink)
        XCTAssertNil(adapter.resolveStorageIdentity(
            scope: scope,
            objectID: 12,
            cloneMappingSupported: false,
            cloneID: nil,
            cloneReferenceCount: nil,
            sharesAllBlocks: false,
            hardLinkRequired: false
        ))
    }

    func testRootClassificationGivesFileProviderPrecedenceOverLocalVolume() {
        let adapter = MacMetadataAdapter()

        XCTAssertEqual(adapter.classifyRoot(MacRootClassificationEvidence(
            volumeIsLocal: true,
            isFileProviderManaged: false
        )), .localAllocated)
        XCTAssertEqual(adapter.classifyRoot(MacRootClassificationEvidence(
            volumeIsLocal: false,
            isFileProviderManaged: false
        )), .mountedNonLocal)
        XCTAssertEqual(adapter.classifyRoot(MacRootClassificationEvidence(
            volumeIsLocal: true,
            isFileProviderManaged: true
        )), .fileProvider)
        XCTAssertEqual(MacScanSource.fileProvider.metric, .providerReportedBytes)
        XCTAssertEqual(MacScanSource.mountedNonLocal.metric, .providerReportedBytes)
    }

    func testSolidStateClassificationAcceptsModernDeviceCharacteristics() {
        let adapter = MacMetadataAdapter()

        XCTAssertTrue(adapter.mediumIsSolidState([
            "Medium Type": "Solid State",
            "Product Name": "APPLE SSD",
        ] as CFDictionary))
        XCTAssertTrue(adapter.mediumIsSolidState([
            "Medium Type": "solid state",
        ] as CFDictionary))
        XCTAssertFalse(adapter.mediumIsSolidState([
            "Medium Type": "Rotational",
        ] as CFDictionary))
        XCTAssertFalse(adapter.mediumIsSolidState([
            "Product Name": "Unknown",
        ] as CFDictionary))
        XCTAssertFalse(adapter.mediumIsSolidState(nil))
    }

    func testReportedSizeAccountingIsStableAcrossProviderMaterializationStates() {
        let adapter = MacMetadataAdapter()
        var status = stat()
        status.st_size = 91_000
        status.st_blocks = 8
        var attributes = MacMetadataAdapter.AttributeValues()
        attributes.allocatedBytes = 4_096
        attributes.logicalBytes = 90_000

        XCTAssertEqual(adapter.reportedBytes(
            source: .localAllocated,
            kind: .regularFile,
            attributes: attributes,
            status: status,
            descriptor: nil
        ), 4_096)
        XCTAssertEqual(adapter.reportedBytes(
            source: .fileProvider,
            kind: .regularFile,
            attributes: attributes,
            status: status,
            descriptor: nil
        ), 90_000)

        attributes.allocatedBytes = 65_536
        XCTAssertEqual(adapter.reportedBytes(
            source: .fileProvider,
            kind: .regularFile,
            attributes: attributes,
            status: status,
            descriptor: nil
        ), 90_000, "local materialization must not change provider-mode accounting")
        XCTAssertEqual(adapter.reportedBytes(
            source: .fileProvider,
            kind: .directory,
            attributes: attributes,
            status: status,
            descriptor: nil
        ), 0, "provider directories contribute descendants, not inode length")

        attributes.logicalBytes = nil
        XCTAssertEqual(adapter.reportedBytes(
            source: .mountedNonLocal,
            kind: .regularFile,
            attributes: attributes,
            status: status,
            descriptor: nil
        ), 91_000)
    }

    /// Cloud placeholders follow the shared policy on a real provider
    /// tree. Set DISKIT_TEST_DATALESS_ROOT to a folder holding dataless files:
    /// iCloud Drive's folder is a provider root, measured by provider-reported
    /// logical size; a local folder above it measures local allocation (0 for
    /// a dataless file). Either way they raise no issue and stay dataless.
    func testDatalessFilesCountLocalAllocationWithoutIssues() async throws {
        let configured = ProcessInfo.processInfo.environment["DISKIT_TEST_DATALESS_ROOT"]
        try XCTSkipUnless(configured != nil, "Set DISKIT_TEST_DATALESS_ROOT to run this provider check.")
        let root = configured!
        func datalessCensus() -> (files: Int, directories: Int, localBytes: UInt64, logicalBytes: UInt64) {
            var census = (files: 0, directories: 0, localBytes: UInt64(0), logicalBytes: UInt64(0))
            for relative in FileManager.default.enumerator(atPath: root)?.allObjects as? [String] ?? [] {
                var status = stat()
                guard lstat((root as NSString).appendingPathComponent(relative), &status) == 0,
                      status.st_flags & UInt32(SF_DATALESS) != 0 else { continue }
                if status.st_mode & S_IFMT == S_IFDIR {
                    census.directories += 1
                } else {
                    census.files += 1
                    census.localBytes += UInt64(status.st_blocks) * 512
                    census.logicalBytes += UInt64(status.st_size)
                }
            }
            return census
        }
        let before = datalessCensus()
        try XCTSkipIf(before.files == 0, "\(root) holds no dataless files.")

        let service = ScanService()
        let handle = try await service.startScan(ScanRequest(
            root: MacMetadataAdapter().scanRootToken(atPath: root)
        ))
        var finished: ScanFinished?
        for await event in handle.events {
            if case let .finished(value) = event { finished = value }
            if event.isTraversalTerminal { break }
        }
        let summary = try XCTUnwrap(finished, "the scan did not finish")
        var dataless: [NodeRecord] = []
        var focuses = [NodeID(rawValue: 0)]
        var queried: Set<NodeID> = []
        while let focus = focuses.popLast() {
            guard queried.insert(focus).inserted else { continue }
            let page = try await service.projection(HierarchyQuery(
                scan: handle.id, focusedNode: focus, visibleDepth: 64
            ))
            for item in page.items {
                if item.record.flags.contains(.dataless) && item.record.kind != .directory {
                    dataless.append(item.record)
                }
                if item.hasHiddenDescendants { focuses.append(item.record.id) }
            }
        }

        XCTAssertEqual(dataless.count, before.files)
        XCTAssertTrue(dataless.allSatisfy { $0.reportedBytes != nil && $0.completeness == .complete })
        let providerRoot = FileManager.default.isUbiquitousItem(at: URL(fileURLWithPath: root))
        XCTAssertEqual(dataless.reduce(UInt64(0)) { $0 + ($1.reportedBytes ?? 0) },
                       providerRoot ? before.logicalBytes : before.localBytes)
        if before.directories == 0 {
            XCTAssertFalse(summary.progress.issueCounts.contains { $0.category == .materializationRequired })
        }
        let after = datalessCensus()
        XCTAssertEqual(after.files, before.files, "the scan materialized dataless files")
        print("cloud placeholders root=\(root) provider=\(providerRoot) dataless files=\(before.files) " +
              "directories=\(before.directories) localBytes=\(before.localBytes) " +
              "logicalBytes=\(before.logicalBytes) issues=\(summary.progress.issueCount) " +
              "completeness=\(summary.completeness)")
    }

    func testDatalessAndNonLocalFlagsReachPortableRecords() {
        let record = MacEntry(
            displayName: "placeholder",
            comparisonName: Array("placeholder".utf8),
            kind: .regularFile,
            reportedBytes: 123,
            storageIdentity: nil,
            inspectionIdentity: nil,
            flags: [.dataless, .nonLocal],
            issues: [],
            directory: nil
        ).discoveredEntry

        XCTAssertTrue(record.flags.contains(.dataless))
        XCTAssertTrue(record.flags.contains(.nonLocal))
    }

    func testEntryIssuesMapToPortableNodeFlags() {
        let entry = MacEntry(
            displayName: "lost",
            comparisonName: Array("lost".utf8),
            kind: .directory,
            reportedBytes: nil,
            storageIdentity: nil,
            inspectionIdentity: nil,
            flags: [],
            issues: [.permissionDenied, .vanished, .metadataUnavailable, .mountBoundary],
            directory: nil
        ).discoveredEntry

        XCTAssertTrue(entry.flags.contains(.inaccessible))
        XCTAssertTrue(entry.flags.contains(.vanished))
        XCTAssertTrue(entry.flags.contains(.metadataUnavailable))
        XCTAssertTrue(entry.flags.contains(.mountBoundary))
    }

    func testScanBoundaryTraversesFixtureAndConsumesRootTokenOnce() async throws {
        let nested = fixtureURL.appendingPathComponent("nested", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: false)
        XCTAssertTrue(FileManager.default.createFile(
            atPath: nested.appendingPathComponent("payload").path,
            contents: Data(repeating: 1, count: 8_192)
        ))

        let adapter = MacMetadataAdapter()
        let token = adapter.scanRootToken(atPath: fixtureURL.path)
        let service = ScanService()
        let handle = try await service.startScan(ScanRequest(root: token))
        var terminal: ScanEvent?
        for await event in handle.events {
            terminal = event
            switch event {
            case .finished, .cancelled, .failed: break
            case .started, .changed, .snapshotInvalidated: continue
            }
            break
        }

        guard case .finished = terminal else { return XCTFail("real adapter scan did not finish") }
        let summary = try await service.summary(handle.id)
        XCTAssertEqual(summary.nodeCount, 3)
        XCTAssertEqual(summary.root.completeness, .complete)

        do {
            _ = try await service.startScan(ScanRequest(root: token), replacing: handle.id)
            XCTFail("adapter root capabilities are single use")
        } catch {
            XCTAssertEqual(error as? ScanStartError, .invalidOrExpiredRootToken)
        }
        let retained = try await service.summary(handle.id)
        XCTAssertEqual(retained.nodeCount, 3, "failed replacement must retain the visible result")
    }

    func testAPFSVolumeGroupCapacityFixtureUsesSharedIdentityAndBoundedUsage() throws {
        let root = try XCTUnwrap(MacMetadataAdapter.volumeStatistics(atPath: "/"))
        XCTAssertGreaterThan(root.capacityBytes, 0)
        XCTAssertLessThanOrEqual(root.usedBytes, root.capacityBytes)

        let dataPath = "/System/Volumes/Data"
        guard FileManager.default.fileExists(atPath: dataPath) else {
            throw XCTSkip("startup Data namespace is unavailable")
        }
        let data = try XCTUnwrap(MacMetadataAdapter.volumeStatistics(atPath: dataPath))
        XCTAssertEqual(root.identity, data.identity)
        XCTAssertEqual(root.capacityBytes, data.capacityBytes)
        // Each call samples live available capacity independently. Other filesystem
        // activity can change usage between calls even for the same volume group.
        XCTAssertLessThanOrEqual(data.usedBytes, data.capacityBytes)
        XCTAssertTrue(try MacMetadataAdapter().resolveRoot(atPath: "/").metadata.isVolumeRoot)
        XCTAssertFalse(try MacMetadataAdapter().resolveRoot(atPath: dataPath).metadata.isVolumeRoot)
    }

    func testInspectionTargetRejectsSamePathWithReplacementIdentity() async throws {
        let original = fixtureURL.appendingPathComponent("target")
        XCTAssertTrue(FileManager.default.createFile(atPath: original.path, contents: Data([1])))
        let service = ScanService()
        let handle = try await service.startScan(ScanRequest(
            root: MacMetadataAdapter().scanRootToken(atPath: fixtureURL.path)
        ))
        for await event in handle.events {
            if event.isTraversalTerminal { break }
        }
        let hierarchy = try await service.projection(HierarchyQuery(
            scan: handle.id,
            focusedNode: NodeID(rawValue: 0),
            visibleDepth: 1
        ))
        let node = try XCTUnwrap(hierarchy.items.first { $0.displayName == "target" }?.record.id)
        let target = try await service.inspectionTarget(scan: handle.id, node: node)
        try await target.revalidate()

        try FileManager.default.moveItem(
            at: original,
            to: fixtureURL.appendingPathComponent("old-target")
        )
        XCTAssertTrue(FileManager.default.createFile(atPath: original.path, contents: Data([2])))
        do {
            try await target.revalidate()
            XCTFail("a replacement at the same path must not validate")
        } catch {}
        do {
            _ = try await service.inspectionTarget(scan: handle.id, node: node)
            XCTFail("the query must reject a replaced target")
        } catch {
            XCTAssertEqual(error as? QueryError, .inspectionTargetUnavailable)
        }
    }

    // Reveal, Quick Look, Open and Gather revalidate the item. That must not
    // open it: a FIFO would block, and an unreadable item would count as changed.
    func testInspectionValidatesFIFOsAndUnreadableItemsWithoutOpeningThem() async throws {
        XCTAssertEqual(mkfifo(fixtureURL.appendingPathComponent("pipe").path, 0o600), 0)
        let unreadable = fixtureURL.appendingPathComponent("unreadable.txt")
        XCTAssertTrue(FileManager.default.createFile(atPath: unreadable.path, contents: Data([1, 2, 3])))
        let sealed = fixtureURL.appendingPathComponent("sealed", isDirectory: true)
        try FileManager.default.createDirectory(at: sealed, withIntermediateDirectories: false)
        let (service, handle) = try await completedScan()
        XCTAssertEqual(chmod(unreadable.path, 0), 0)
        XCTAssertEqual(chmod(sealed.path, 0), 0)
        defer { _ = chmod(unreadable.path, 0o600); _ = chmod(sealed.path, 0o700) }
        let probe = open(unreadable.path, O_RDONLY | O_CLOEXEC)
        if probe >= 0 { close(probe) }
        try XCTSkipIf(probe >= 0, "this user can read mode-000 files")
        for name in ["pipe", "unreadable.txt", "sealed"] {
            let id = try await node(named: name, service: service, handle: handle)
            let result = try await finishes {
                let target = try await service.inspectionTarget(scan: handle.id, node: id)
                try await target.revalidate()
            }
            let outcome = try XCTUnwrap(result, "\(name): inspection must not block")
            if case let .failure(error) = outcome { XCTFail("\(name): \(error)") }
        }
    }

    // With Follow Links, a link to a FIFO is not a folder to enter and must
    // not block the scan by opening the FIFO.
    func testFollowedLinkToFIFODoesNotBlockTheScan() async throws {
        XCTAssertEqual(mkfifo(fixtureURL.appendingPathComponent("pipe").path, 0o600), 0)
        try FileManager.default.createSymbolicLink(
            atPath: fixtureURL.appendingPathComponent("link").path,
            withDestinationPath: "pipe"
        )
        let root = fixtureURL.path
        let result = try await finishes {
            let service = ScanService()
            let handle = try await service.startScan(ScanRequest(
                root: MacMetadataAdapter().scanRootToken(atPath: root),
                linkPolicy: .followWithinRoot
            ))
            var terminal: ScanEvent?
            for await event in handle.events {
                if event.isTraversalTerminal { terminal = event; break }
            }
            guard case .finished = terminal else {
                return XCTFail("the scan must finish, not end with \(String(describing: terminal))")
            }
            let hierarchy = try await service.projection(HierarchyQuery(
                scan: handle.id,
                focusedNode: NodeID(rawValue: 0),
                visibleDepth: 1
            ))
            let link = try XCTUnwrap(hierarchy.items.first { $0.displayName == "link" }?.record)
            XCTAssertEqual(link.kind, .symbolicLink)
            XCTAssertEqual(link.flags, .followedSymbolicLink)
            XCTAssertEqual(link.completeness, .complete)
        }
        let outcome = try XCTUnwrap(result, "the scan must finish")
        if case let .failure(error) = outcome { XCTFail("\(error)") }
    }

    /// `alias` at the root links to `real/target`, one level further down, so
    /// a scan reaches the link before the real folder and marks that folder
    /// repeated. Beneath the target: `direct.txt` and `sub/deep/payload`.
    private func makeAliasFirstFixture() throws {
        let target = fixtureURL.appendingPathComponent("real/target", isDirectory: true)
        let deep = target.appendingPathComponent("sub/deep", isDirectory: true)
        try FileManager.default.createDirectory(at: deep, withIntermediateDirectories: true)
        XCTAssertTrue(FileManager.default.createFile(
            atPath: target.appendingPathComponent("direct.txt").path, contents: Data([1, 2, 3])))
        XCTAssertTrue(FileManager.default.createFile(
            atPath: deep.appendingPathComponent("payload").path, contents: Data(repeating: 1, count: 8_192)))
        XCTAssertEqual(symlink("real/target", fixtureURL.appendingPathComponent("alias").path), 0)
    }

    private func scannedItems(_ service: ScanService, _ handle: ScanHandle) async throws -> [HierarchyItem] {
        try await service.projection(HierarchyQuery(
            scan: handle.id,
            focusedNode: NodeID(rawValue: 0),
            visibleDepth: 4
        )).items
    }

    // With Follow Links, the folders beneath a followed link are entered, and
    // Reveal, Quick Look, Open and Gather can resolve the items found there.
    func testScanEntersFoldersBeneathAFollowedLinkAndInspectsThem() async throws {
        try makeAliasFirstFixture()
        let (service, handle) = try await completedScan(linkPolicy: .followWithinRoot)
        let summary = try await service.summary(handle.id)
        XCTAssertEqual(summary.root.completeness, .complete, "no folder beneath the link may fail to list")
        let items = try await scannedItems(service, handle)
        let alias = try XCTUnwrap(items.first { $0.displayName == "alias" }?.record)
        XCTAssertTrue(alias.flags.contains(.followedSymbolicLink))
        let target = try XCTUnwrap(items.first { $0.displayName == "target" }?.record)
        XCTAssertTrue(target.flags.contains(.repeatedDirectory), "the scan must reach the link first")
        let direct = try XCTUnwrap(items.first { $0.displayName == "direct.txt" }?.record)
        XCTAssertEqual(direct.parent, alias.id)
        var parent = alias.id
        for name in ["sub", "deep", "payload"] {
            let record = try XCTUnwrap(
                items.first { $0.displayName == name }?.record, "\(name) is missing beneath the link")
            XCTAssertEqual(record.parent, parent, name)
            XCTAssertEqual(record.completeness, .complete, name)
            parent = record.id
        }
        for name in ["direct.txt", "sub", "deep", "payload"] {
            let node = try XCTUnwrap(items.first { $0.displayName == name }?.record.id)
            do {
                let inspected = try await service.inspectionTarget(scan: handle.id, node: node)
                try await inspected.revalidate()
            } catch {
                XCTFail("\(name) beneath the link must resolve: \(error)")
            }
        }
    }

    /// Scans the alias-first fixture, requires a folder beneath the link to
    /// list and a direct child and a nested item to resolve, runs `change`,
    /// then requires all of them to be refused.
    private func assertItemsBeneathAliasAreRefused(after change: () throws -> Void) async throws {
        let adapter = MacMetadataAdapter()
        let root = try adapter.resolveRoot(atPath: fixtureURL.path)
        let alias = try XCTUnwrap(
            adapter.enumerate(root.directory, linkPolicy: .followWithinRoot)
                .entries.first { $0.displayName == "alias" }?.directory)
        let sub = try XCTUnwrap(
            adapter.enumerate(alias, linkPolicy: .followWithinRoot)
                .entries.first { $0.displayName == "sub" }?.directory)
        XCTAssertEqual(
            try adapter.enumerate(sub, linkPolicy: .followWithinRoot).entries.map(\.displayName), ["deep"])

        let (service, handle) = try await completedScan(linkPolicy: .followWithinRoot)
        let items = try await scannedItems(service, handle)
        var resolved: [(name: String, node: NodeID, target: InspectionTarget)] = []
        for name in ["direct.txt", "payload"] {
            let node = try XCTUnwrap(items.first { $0.displayName == name }?.record.id)
            let target = try await service.inspectionTarget(scan: handle.id, node: node)
            try await target.revalidate()
            resolved.append((name, node, target))
        }

        try change()

        XCTAssertThrowsError(try adapter.enumerate(alias, linkPolicy: .followWithinRoot))
        XCTAssertThrowsError(try adapter.enumerate(sub, linkPolicy: .followWithinRoot))
        for (name, node, target) in resolved {
            do {
                try await target.revalidate()
                XCTFail("\(name): a resolved item must not revalidate through the changed link")
            } catch {}
            do {
                _ = try await service.inspectionTarget(scan: handle.id, node: node)
                XCTFail("\(name): the query must refuse an item beneath the changed link")
            } catch {
                XCTAssertEqual(error as? QueryError, .inspectionTargetUnavailable, name)
            }
        }
    }

    private func relinkAlias(to destination: String) {
        let alias = fixtureURL.appendingPathComponent("alias").path
        XCTAssertEqual(unlink(alias), 0)
        XCTAssertEqual(symlink(destination, alias), 0)
    }

    // The link now names another folder in the root that holds the same
    // names: the identity check refuses it.
    func testFollowedLinkReplacedAfterTheScanIsRefusedBeneathTheLink() async throws {
        try makeAliasFirstFixture()
        try await assertItemsBeneathAliasAreRefused {
            try FileManager.default.copyItem(
                at: fixtureURL.appendingPathComponent("real/target"),
                to: fixtureURL.appendingPathComponent("real/other"))
            relinkAlias(to: "real/other")
        }
    }

    // The scanned folder itself moves outside the root and the link follows
    // it there. Every identity still matches, so only the confinement beneath
    // the root refuses it.
    func testFollowedLinkEscapingTheRootAfterTheScanIsRefusedBeneathTheLink() async throws {
        try makeAliasFirstFixture()
        let outside = fixtureURL.deletingLastPathComponent()
            .appendingPathComponent("DiskitMacAdapterTests-outside-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: outside) }
        try await assertItemsBeneathAliasAreRefused {
            try FileManager.default.moveItem(
                at: fixtureURL.appendingPathComponent("real/target"),
                to: outside.appendingPathComponent("target"))
            relinkAlias(to: "../\(outside.lastPathComponent)/target")
        }
    }

    // Scans keep materialization off for the process; the app's own file
    // operations turn it on for their thread only, then restore it.
    func testDatalessMaterializationIsScopedToTheCallingThread() throws {
        let type = IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES
        let thread = getiopolicy_np(type, IOPOL_SCOPE_THREAD)
        let process = getiopolicy_np(type, IOPOL_SCOPE_PROCESS)
        let inside = try MacMetadataAdapter.withDatalessMaterialization {
            (getiopolicy_np(type, IOPOL_SCOPE_THREAD), getiopolicy_np(type, IOPOL_SCOPE_PROCESS))
        }
        XCTAssertEqual(inside.0, IOPOL_MATERIALIZE_DATALESS_FILES_ON)
        XCTAssertEqual(inside.1, process)
        XCTAssertEqual(getiopolicy_np(type, IOPOL_SCOPE_THREAD), thread)
        XCTAssertEqual(getiopolicy_np(type, IOPOL_SCOPE_PROCESS), process)
    }

    // A thread whose policy cannot be read, switched on or put back must not
    // run file operations as if it had been. Real refusals of the policy
    // calls were not reproduced, so the calls are injected.
    func testMaterializationScopeThrowsBeforeBodyWhenThePolicyReadFails() {
        var bodyRan = false
        var setCalls = 0
        XCTAssertThrowsError(try MacMetadataAdapter.withDatalessMaterialization(
            getPolicy: { _, _ in errno = EPERM; return -1 },
            setPolicy: { _, _, _ in setCalls += 1; return 0 }
        ) { bodyRan = true }) { error in
            XCTAssertEqual(Self.ioCode(of: error), EPERM)
        }
        XCTAssertFalse(bodyRan)
        XCTAssertEqual(setCalls, 0)
    }

    func testMaterializationScopeThrowsBeforeBodyWhenEnablingFails() {
        var bodyRan = false
        XCTAssertThrowsError(try MacMetadataAdapter.withDatalessMaterialization(
            getPolicy: { _, _ in IOPOL_MATERIALIZE_DATALESS_FILES_OFF },
            setPolicy: { _, _, _ in errno = EPERM; return -1 }
        ) { bodyRan = true }) { error in
            XCTAssertEqual(Self.ioCode(of: error), EPERM)
        }
        XCTAssertFalse(bodyRan)
    }

    func testMaterializationScopeReportsAFailedRestoreAfterBodysOwnError() {
        struct BodyFailure: Error {}
        var requested: [Int32] = []
        let restoreFails: (Int32, Int32, Int32) -> Int32 = { _, _, policy in
            requested.append(policy)
            guard policy == IOPOL_MATERIALIZE_DATALESS_FILES_ON else {
                errno = EPERM
                return -1
            }
            return 0
        }
        var bodyRan = false
        XCTAssertThrowsError(try MacMetadataAdapter.withDatalessMaterialization(
            getPolicy: { _, _ in IOPOL_MATERIALIZE_DATALESS_FILES_OFF },
            setPolicy: restoreFails
        ) { bodyRan = true }) { error in
            XCTAssertEqual(Self.ioCode(of: error), EPERM)
        }
        XCTAssertTrue(bodyRan)
        XCTAssertEqual(requested, [
            IOPOL_MATERIALIZE_DATALESS_FILES_ON, IOPOL_MATERIALIZE_DATALESS_FILES_OFF,
        ])
        XCTAssertThrowsError(try MacMetadataAdapter.withDatalessMaterialization(
            getPolicy: { _, _ in IOPOL_MATERIALIZE_DATALESS_FILES_OFF },
            setPolicy: restoreFails
        ) { throw BodyFailure() }) { error in
            XCTAssertTrue(error is BodyFailure, "\(error)")
        }
    }

    private static func ioCode(of error: Error) -> Int32? {
        guard case let MacAdapterError.io(_, code) = error else { return nil }
        return code
    }

    // A cancelled scan discards a folder's listing, so enumeration stops early.
    func testCancelledEnumerationStopsEarly() async throws {
        for index in 0..<1_000 {
            XCTAssertTrue(FileManager.default.createFile(
                atPath: fixtureURL.appendingPathComponent("file-\(index)").path, contents: nil))
        }
        let path = fixtureURL.path
        let task = Task { () throws -> Int in
            let adapter = MacMetadataAdapter()
            let root = try adapter.resolveRoot(atPath: path)
            withUnsafeCurrentTask { $0?.cancel() }
            return try adapter.enumerate(root.directory).entries.count
        }
        do {
            let count = try await task.value
            XCTAssertLessThan(count, 1_000)
        } catch is CancellationError {}
    }

    func testInspectionResolverDoesNotRetainScanRootDescriptorLease() throws {
        let adapter = MacMetadataAdapter()
        var resolved: ResolvedMacRoot? = try adapter.resolveRoot(atPath: fixtureURL.path)
        weak let rootLease = resolved?.directory.rootLease
        XCTAssertNotNil(rootLease)

        let resolver = adapter.inspectionResolver(
            atPath: fixtureURL.path,
            expectedRoot: try XCTUnwrap(resolved?.directory.identity)
        )
        withExtendedLifetime(resolver) {
            resolved = nil
            XCTAssertNil(
                rootLease,
                "retained inspection capabilities must reacquire the root only for an action"
            )
        }
    }

    private func writeBundleInfo(packageType: String, at url: URL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let value: [String: String] = [
            "CFBundleIdentifier": "test.\(UUID().uuidString)",
            "CFBundlePackageType": packageType,
        ]
        let data = try PropertyListSerialization.data(
            fromPropertyList: value,
            format: .xml,
            options: 0
        )
        try data.write(to: url)
    }

    private func markAsFinderBundle(_ url: URL) throws {
        var finderInfo = [UInt8](repeating: 0, count: 32)
        finderInfo[8] = 0x20 // Public FinderInfo kHasBundle flag (big endian 0x2000).
        let result = finderInfo.withUnsafeBytes { bytes in
            url.path.withCString { path in
                "com.apple.FinderInfo".withCString { name in
                    setxattr(path, name, bytes.baseAddress, bytes.count, 0, 0)
                }
            }
        }
        guard result == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
    }

    private func assertEntry(_ lhs: MacEntry, equals rhs: MacEntry, name: String) {
        XCTAssertEqual(lhs.comparisonName, rhs.comparisonName, name)
        XCTAssertEqual(lhs.kind, rhs.kind, name)
        XCTAssertEqual(lhs.reportedBytes, rhs.reportedBytes, name)
        XCTAssertEqual(lhs.storageIdentity, rhs.storageIdentity, name)
        XCTAssertEqual(lhs.inspectionIdentity, rhs.inspectionIdentity, name)
        XCTAssertEqual(lhs.flags, rhs.flags, name)
        XCTAssertEqual(lhs.issues, rhs.issues, name)
        XCTAssertEqual(lhs.directory != nil, rhs.directory != nil, name)
    }
}

private extension ScanEvent {
    var isTraversalTerminal: Bool {
        switch self {
        case .finished, .cancelled, .failed: true
        case .started, .changed, .snapshotInvalidated: false
        }
    }
}
