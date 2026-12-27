import Darwin
import DiskitScanner
import Foundation

func unsignedDeviceID(_ value: dev_t) -> UInt64 {
    UInt64(UInt32(bitPattern: value))
}

public struct PackageClassificationMeasurement: Hashable, Sendable {
    public let callCount: UInt64
    public let positiveCount: UInt64
    public let fallbackCount: UInt64
    public let summedDuration: Duration
}

/// Opt-in aggregate measurement for package classification. Production callers
/// that do not supply a recorder avoid both clock reads and synchronization.
public final class PackageClassificationMeasurementRecorder: @unchecked Sendable {
    private var lock = os_unfair_lock_s()
    private var callCount: UInt64 = 0
    private var positiveCount: UInt64 = 0
    private var fallbackCount: UInt64 = 0
    private var summedDuration: Duration = .zero

    public init() {}

    public func snapshot() -> PackageClassificationMeasurement {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        return PackageClassificationMeasurement(
            callCount: callCount,
            positiveCount: positiveCount,
            fallbackCount: fallbackCount,
            summedDuration: summedDuration
        )
    }

    fileprivate func record(isPackage: Bool, usedFallback: Bool, duration: Duration) {
        os_unfair_lock_lock(&lock)
        callCount += 1
        if isPackage { positiveCount += 1 }
        if usedFallback { fallbackCount += 1 }
        summedDuration += duration
        os_unfair_lock_unlock(&lock)
    }
}

public struct FinderInfoBulkMeasurement: Hashable, Sendable {
    public let attemptedDirectories: UInt64
    public let completedDirectories: UInt64
    public let bulkCalls: UInt64
    public let records: UInt64
    public let recordBytes: UInt64
    public let directoryRecords: UInt64
    public let finderInfoRecords: UInt64
    public let directoryFinderInfoRecords: UInt64
    public let directoryBundleFlags: UInt64
    public let oraclePositiveDirectories: UInt64
    public let bundleFlagTruePositives: UInt64
    public let bundleFlagFalsePositives: UInt64
    public let oraclePositivesWithoutBundleFlag: UInt64
}

public final class FinderInfoBulkMeasurementRecorder: @unchecked Sendable {
    private var lock = os_unfair_lock_s()
    private var value = FinderInfoBulkMeasurement(
        attemptedDirectories: 0,
        completedDirectories: 0,
        bulkCalls: 0,
        records: 0,
        recordBytes: 0,
        directoryRecords: 0,
        finderInfoRecords: 0,
        directoryFinderInfoRecords: 0,
        directoryBundleFlags: 0,
        oraclePositiveDirectories: 0,
        bundleFlagTruePositives: 0,
        bundleFlagFalsePositives: 0,
        oraclePositivesWithoutBundleFlag: 0
    )

    public init() {}

    public func snapshot() -> FinderInfoBulkMeasurement {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        return value
    }

    fileprivate func record(_ sample: FinderInfoBulkMeasurement) {
        os_unfair_lock_lock(&lock)
        value = FinderInfoBulkMeasurement(
            attemptedDirectories: value.attemptedDirectories + sample.attemptedDirectories,
            completedDirectories: value.completedDirectories + sample.completedDirectories,
            bulkCalls: value.bulkCalls + sample.bulkCalls,
            records: value.records + sample.records,
            recordBytes: value.recordBytes + sample.recordBytes,
            directoryRecords: value.directoryRecords + sample.directoryRecords,
            finderInfoRecords: value.finderInfoRecords + sample.finderInfoRecords,
            directoryFinderInfoRecords: value.directoryFinderInfoRecords
                + sample.directoryFinderInfoRecords,
            directoryBundleFlags: value.directoryBundleFlags + sample.directoryBundleFlags,
            oraclePositiveDirectories: value.oraclePositiveDirectories
                + sample.oraclePositiveDirectories,
            bundleFlagTruePositives: value.bundleFlagTruePositives
                + sample.bundleFlagTruePositives,
            bundleFlagFalsePositives: value.bundleFlagFalsePositives
                + sample.bundleFlagFalsePositives,
            oraclePositivesWithoutBundleFlag: value.oraclePositivesWithoutBundleFlag
                + sample.oraclePositivesWithoutBundleFlag
        )
        os_unfair_lock_unlock(&lock)
    }
}

public struct StableIdentityOpportunityMeasurement: Hashable, Sendable {
    public let capacity: Int
    public let callsWithIdentity: UInt64
    public let callsWithoutIdentity: UInt64
    public let uniqueIdentities: UInt64
    public let repeatCalls: UInt64
    public let repeatedPositiveCalls: UInt64
    public let conflictingResults: UInt64
    public let untrackedAfterCapacity: UInt64
}

public final class StableIdentityOpportunityRecorder: @unchecked Sendable {
    private var lock = os_unfair_lock_s()
    private let capacity: Int
    private var results: [FileIdentity: Bool] = [:]
    private var callsWithIdentity: UInt64 = 0
    private var callsWithoutIdentity: UInt64 = 0
    private var repeatCalls: UInt64 = 0
    private var repeatedPositiveCalls: UInt64 = 0
    private var conflictingResults: UInt64 = 0
    private var untrackedAfterCapacity: UInt64 = 0

    public init(capacity: Int = 524_288) {
        precondition(capacity > 0)
        self.capacity = capacity
        results.reserveCapacity(min(capacity, 524_288))
    }

    public func snapshot() -> StableIdentityOpportunityMeasurement {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        return StableIdentityOpportunityMeasurement(
            capacity: capacity,
            callsWithIdentity: callsWithIdentity,
            callsWithoutIdentity: callsWithoutIdentity,
            uniqueIdentities: UInt64(results.count),
            repeatCalls: repeatCalls,
            repeatedPositiveCalls: repeatedPositiveCalls,
            conflictingResults: conflictingResults,
            untrackedAfterCapacity: untrackedAfterCapacity
        )
    }

    fileprivate func record(identity: FileIdentity?, result: Bool) {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        guard let identity else {
            callsWithoutIdentity += 1
            return
        }
        callsWithIdentity += 1
        if let previous = results[identity] {
            repeatCalls += 1
            if result { repeatedPositiveCalls += 1 }
            if previous != result { conflictingResults += 1 }
        } else if results.count < capacity {
            results[identity] = result
        } else {
            untrackedAfterCapacity += 1
        }
    }
}

/// Bulk enumeration buffers reused across directories, as dfdu pools its own:
/// each is allocated and zeroed once, then lent, with its decoded-record
/// container, to one directory at a time. The pool keeps every buffer it lent,
/// one per enumeration that ran at once.
///
/// A scan's enumeration also lends the folder's entries, with the names they
/// share, in a pooled `TraversalListing` that the scanner returns once the
/// store has copied them. The pool keeps every listing it lent
/// too: one per folder in flight between its enumeration's end and its
/// insertion, which is the results waiting for the scanner and the one it
/// inserts. The scanner hands out no folder while more results wait than
/// its concurrency, so that is at most twice the concurrency and one; with
/// the bulk buffers, about three times the concurrency in all. A listing
/// and a scratch's pending entries keep storage for at most
/// `pooledEntryLimit` entries.
final class BulkBufferPool: TraversalListingPool, @unchecked Sendable {
    private let lock = NSLock()
    private var buffers: [MacMetadataAdapter.BulkScratch] = []
    private var listings: [TraversalListing] = []

    fileprivate func checkOut() -> MacMetadataAdapter.BulkScratch? {
        lock.lock()
        defer { lock.unlock() }
        return buffers.popLast()
    }

    fileprivate func checkIn(_ buffer: MacMetadataAdapter.BulkScratch) {
        lock.lock()
        buffers.append(buffer)
        lock.unlock()
    }

    /// The folder's entries, made by `transform` from `pending`, in a pooled
    /// listing lent with the folder's names, taken from `names`; nil for a
    /// folder without entries. Empties `pending`, keeping its capacity.
    func lend(
        names: inout PackedNameScratch,
        pending: inout [MacEntry],
        _ transform: (MacEntry) -> TraversalEntry
    ) -> TraversalListing? {
        guard !pending.isEmpty else { return nil }
        lock.lock()
        let pooled = listings.popLast()
        lock.unlock()
        let listing = pooled ?? TraversalListing()
        let buffer = listing.lend(from: self, names: &names)
        listing.reserveCapacity(pending.count)
        for entry in pending { listing.append(transform(entry.packing(buffer))) }
        pending.removeAll(keepingCapacity: pending.count <= pooledEntryLimit)
        return listing
    }

    func checkIn(_ listing: TraversalListing) {
        lock.lock()
        listings.append(listing)
        lock.unlock()
    }
}

/// Foundation's package answers per folder name extension, kept for one
/// adapter (the app makes one per scan), so a later scan sees an extension an
/// app claims meanwhile.
/// simplified: it keeps the first 4,096 extensions; past that, a new
/// extension is asked of Foundation for every folder, as before the memo.
final class PackageExtensionMemo: @unchecked Sendable {
    private let lock = NSLock()
    private var answers: [[UInt8]: Bool] = [:]
    /// The lookup key, refilled in place under the lock, so a lookup copies
    /// the extension without allocating.
    private var key: [UInt8] = []

    func answer(for suffix: UnsafeRawBufferPointer) -> Bool? {
        lock.lock()
        defer { lock.unlock() }
        key.removeAll(keepingCapacity: true)
        key.append(contentsOf: suffix)
        return answers[key]
    }

    func record(_ answer: Bool, for suffix: UnsafeRawBufferPointer) {
        lock.lock()
        if answers.count < 4_096 { answers[Array(suffix)] = answer }
        lock.unlock()
    }
}

public struct MacMetadataAdapter: Sendable {
    enum DirectoryEnumerationStrategy: Sendable {
        case bulkWithEstablishedFallback
        case establishedOnly
    }

    enum EntryMetadataStrategy: Sendable {
        case atomicWithEstablishedFallback
        case establishedOnly
    }

    enum PackageClassificationStrategy: Equatable, Sendable {
        case automatic
        case foundationOracleOnly
    }

    enum PackageClassificationUnknownReason: CaseIterable, Sendable {
        case missingDescriptor
        case missingIdentity
        case unsupportedAttributes
        case lookupFailed
        case identityChanged
        case filesystemAmbiguous
    }

    enum PackageClassificationDecision: Sendable {
        case package(FileIdentity)
        case nonPackage(FileIdentity)
        case unknown(PackageClassificationUnknownReason)
    }

    typealias BulkAttributeReader = @Sendable (
        Int32,
        UnsafeMutablePointer<attrlist>,
        UnsafeMutableRawPointer?,
        Int,
        UInt64
    ) -> Int32
    typealias AttributeReader = @Sendable (
        Int32,
        UnsafePointer<CChar>,
        UnsafeMutablePointer<attrlist>,
        UnsafeMutableRawPointer?,
        Int,
        UInt
    ) -> Int32
    typealias PackageClassificationAccelerator = @Sendable (
        Int32,
        FileIdentity
    ) -> PackageClassificationDecision
    typealias PackageClassificationOracle = @Sendable (Int32?) -> Bool

    private let directoryEnumerationStrategy: DirectoryEnumerationStrategy
    private let entryMetadataStrategy: EntryMetadataStrategy
    private let packageClassificationStrategy: PackageClassificationStrategy
    private let packageClassificationMeasurements: PackageClassificationMeasurementRecorder?
    private let packageClassificationAccelerator: PackageClassificationAccelerator?
    private let packageClassificationOracle: PackageClassificationOracle
    private let includeFinderInfoInBulkRecords: Bool
    private let finderInfoBulkMeasurements: FinderInfoBulkMeasurementRecorder?
    private let stableIdentityOpportunity: StableIdentityOpportunityRecorder?
    private let scannerAttribution: MacScannerAttribution?
    /// Whether a listing splits its time into enumeration and metadata,
    /// reading the clock around each entry and bulk call: only for a reader
    /// of the split, the app's DEBUG log or the profilers' attribution.
    /// Otherwise a listing reads no clock, and the time the scanner reads
    /// around it is all enumeration.
    private let splitsStageTimings: Bool
    let bulkBuffers = BulkBufferPool()
    private let bulkAttributeReader: BulkAttributeReader
    private let attributeReader: AttributeReader

    public init(
        packageClassificationMeasurements: PackageClassificationMeasurementRecorder? = nil,
        includeFinderInfoInBulkRecords: Bool = false,
        finderInfoBulkMeasurements: FinderInfoBulkMeasurementRecorder? = nil,
        stableIdentityOpportunity: StableIdentityOpportunityRecorder? = nil,
        splitsStageTimings: Bool = false,
        scannerAttribution: MacScannerAttribution? = nil
    ) {
        directoryEnumerationStrategy = .bulkWithEstablishedFallback
        entryMetadataStrategy = .atomicWithEstablishedFallback
        packageClassificationStrategy = .automatic
        self.packageClassificationMeasurements = packageClassificationMeasurements
        packageClassificationAccelerator = Self.systemPackageClassificationAccelerator(
            extensions: PackageExtensionMemo()
        )
        packageClassificationOracle = Self.systemPackageClassificationOracle
        self.includeFinderInfoInBulkRecords = includeFinderInfoInBulkRecords
        self.finderInfoBulkMeasurements = finderInfoBulkMeasurements
        self.stableIdentityOpportunity = stableIdentityOpportunity
        self.scannerAttribution = scannerAttribution
        self.splitsStageTimings = splitsStageTimings || scannerAttribution != nil
        bulkAttributeReader = Self.systemBulkAttributeReader
        attributeReader = Self.systemAttributeReader
    }

    init(
        directoryEnumerationStrategy: DirectoryEnumerationStrategy = .bulkWithEstablishedFallback,
        entryMetadataStrategy: EntryMetadataStrategy = .atomicWithEstablishedFallback,
        packageClassificationStrategy: PackageClassificationStrategy = .automatic,
        packageClassificationMeasurements: PackageClassificationMeasurementRecorder? = nil,
        packageClassificationAccelerator: PackageClassificationAccelerator? = Self
            .systemPackageClassificationAccelerator(extensions: PackageExtensionMemo()),
        packageClassificationOracle: @escaping PackageClassificationOracle = Self.systemPackageClassificationOracle,
        includeFinderInfoInBulkRecords: Bool = false,
        finderInfoBulkMeasurements: FinderInfoBulkMeasurementRecorder? = nil,
        stableIdentityOpportunity: StableIdentityOpportunityRecorder? = nil,
        splitsStageTimings: Bool = false,
        scannerAttribution: MacScannerAttribution? = nil,
        bulkAttributeReader: @escaping BulkAttributeReader = Self.systemBulkAttributeReader,
        attributeReader: @escaping AttributeReader = Self.systemAttributeReader
    ) {
        self.directoryEnumerationStrategy = directoryEnumerationStrategy
        self.entryMetadataStrategy = entryMetadataStrategy
        self.packageClassificationStrategy = packageClassificationStrategy
        self.packageClassificationMeasurements = packageClassificationMeasurements
        self.packageClassificationAccelerator = packageClassificationAccelerator
        self.packageClassificationOracle = packageClassificationOracle
        self.includeFinderInfoInBulkRecords = includeFinderInfoInBulkRecords
        self.finderInfoBulkMeasurements = finderInfoBulkMeasurements
        self.stableIdentityOpportunity = stableIdentityOpportunity
        self.scannerAttribution = scannerAttribution
        self.splitsStageTimings = splitsStageTimings || scannerAttribution != nil
        self.bulkAttributeReader = bulkAttributeReader
        self.attributeReader = attributeReader
    }

    private static let systemBulkAttributeReader: BulkAttributeReader = {
        descriptor, list, buffer, bufferSize, options in
        getattrlistbulk(descriptor, list, buffer, bufferSize, options)
    }

    private static let systemAttributeReader: AttributeReader = {
        descriptor, name, list, buffer, bufferSize, options in
        getattrlistat(descriptor, name, list, buffer, bufferSize, options)
    }

    private static let systemPackageClassificationOracle: PackageClassificationOracle = {
        descriptor in
        guard let descriptor else { return false }
        return foundationPackageLookup(descriptor) ?? false
    }

    /// Foundation's package answer for the folder open at `descriptor`; nil
    /// when a lookup failed, or when the last component of the path it would
    /// ask about is not `expectedName`.
    private static func foundationPackageLookup(
        _ descriptor: Int32,
        expectedName: UnsafeRawBufferPointer? = nil
    ) -> Bool? {
        // Not zeroed: F_GETPATH writes a NUL-terminated path.
        withUnsafeTemporaryAllocation(of: CChar.self, capacity: Int(MAXPATHLEN)) { buffer in
            let path = buffer.baseAddress!
            guard fcntl(descriptor, F_GETPATH, path) == 0 else { return nil }
            if let expectedName {
                let bytes = UnsafeRawBufferPointer(start: path, count: strlen(path))
                let nameStart = bytes.lastIndex(of: 47).map { $0 + 1 } ?? 0
                guard bytes[nameStart...].elementsEqual(expectedName) else { return nil }
            }
            let url = URL(fileURLWithFileSystemRepresentation: path, isDirectory: true, relativeTo: nil)
            return try? url.resourceValues(forKeys: [.isPackageKey]).isPackage
        }
    }

    /// Classifies most folders without Foundation. Foundation calls a folder a
    /// package when its Finder bundle bit is set or its name extension is a
    /// package type; its contents do not count (Bundle Programming Guide, "How
    /// the system identifies bundles and packages"; compared on every
/// folder of /System/Library). So, with the bundle bit clear, a name
    /// without "." is not a package, and a name with an extension takes
    /// Foundation's answer for the first folder with that extension. A set
    /// bundle bit, a mount point, a name that starts or ends with "." and any
    /// failed lookup are left to Foundation. The name, identity and flags come
    /// from one fgetattrlist on the folder's own descriptor, the object
    /// Foundation's check reads through F_GETPATH.
    private static func systemPackageClassificationAccelerator(
        extensions: PackageExtensionMemo
    ) -> PackageClassificationAccelerator {
        { descriptor, _ in
            var list = attrlist()
            list.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
            let required = attrgroup_t(ATTR_CMN_NAME) | attrgroup_t(ATTR_CMN_DEVID) | attrgroup_t(ATTR_CMN_FILEID)
            list.commonattr = attrgroup_t(ATTR_CMN_RETURNED_ATTRS) | required | attrgroup_t(ATTR_CMN_FNDRINFO)
            list.dirattr = attrgroup_t(ATTR_DIR_MOUNTSTATUS)
            return withUnsafeTemporaryAllocation(byteCount: 2_048, alignment: 8) { buffer in
                guard fgetattrlist(descriptor, &list, buffer.baseAddress, buffer.count, 0) == 0 else {
                    return .unknown(.lookupFailed)
                }
                let bytes = UnsafeRawBufferPointer(buffer)
                func value<T>(at offset: Int) -> T { bytes.loadUnaligned(fromByteOffset: offset, as: T.self) }
                // The reply: length (4), returned set (20), name reference (8),
                // device (4), Finder info (32), file ID (8), mount status (4),
                // then the name. The kernel leaves Finder info out when it reads
                // none for the folder, as Foundation's own lookup then does: no
                // bundle bit.
                let returned: attribute_set_t = value(at: 4)
                let hasFinderInfo = returned.commonattr & attrgroup_t(ATTR_CMN_FNDRINFO) != 0
                let fileIDOffset = hasFinderInfo ? 68 : 36
                let length: UInt32 = value(at: 0)
                let reference: attrreference_t = value(at: 24)
                let nameStart = 24 + Int(reference.attr_dataoffset)
                let nameEnd = nameStart + Int(reference.attr_length)
                guard returned.commonattr & required == required,
                      returned.dirattr & attrgroup_t(ATTR_DIR_MOUNTSTATUS) != 0,
                      nameStart >= fileIDOffset + 12, nameEnd > nameStart,
                      nameEnd <= min(Int(length), bytes.count) else {
                    return .unknown(.unsupportedAttributes)
                }
                let identity = FileIdentity(device: unsignedDeviceID(value(at: 32)), object: value(at: fileIDOffset))
                let mountStatus: UInt32 = value(at: fileIDOffset + 8)
                guard !hasFinderInfo || bytes[36 + 8] & 0x20 == 0,
                      mountStatus & UInt32(DIR_MNTSTATUS_MNTPOINT) == 0 else {
                    return .unknown(.filesystemAmbiguous)
                }
                // The name and its extension are read in place, without the
                // NUL the kernel ends the name with.
                let name = UnsafeRawBufferPointer(
                    rebasing: bytes[nameStart..<(bytes[nameEnd - 1] == 0 ? nameEnd - 1 : nameEnd)]
                )
                guard let dot = name.lastIndex(of: 46) else { return .nonPackage(identity) }
                guard dot > 0, dot < name.count - 1 else { return .unknown(.filesystemAmbiguous) }
                let suffix = UnsafeRawBufferPointer(rebasing: name[(dot + 1)...])
                if let known = extensions.answer(for: suffix) {
                    return known ? .package(identity) : .nonPackage(identity)
                }
                guard let isPackage = foundationPackageLookup(descriptor, expectedName: name) else {
                    return .unknown(.lookupFailed)
                }
                extensions.record(isPackage, for: suffix)
                return isPackage ? .package(identity) : .nonPackage(identity)
            }
        }
    }

    /// Prevents ordinary metadata scans from materializing File Provider data.
    /// Call before creating traversal workers; the policy is process-wide.
    public static func prepareProcessForMetadataOnlyScanning() throws {
        if setiopolicy_np(
            IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES,
            IOPOL_SCOPE_PROCESS,
            IOPOL_MATERIALIZE_DATALESS_FILES_OFF
        ) != 0 {
            throw MacAdapterError.metadataOnlyPolicyUnavailable(errno)
        }
    }

    /// Runs `body` with dataless-file materialization on for the calling
    /// thread only. The scan policy above stays in force for the process, but
    /// the app's own copies and moves must read evicted cloud files. `body`
    /// must be synchronous, so it stays on this thread; the thread's previous
    /// policy is restored afterwards. Throws before `body` runs when that
    /// policy cannot be read or materialization cannot be turned on, and
    /// after it when the restore fails, unless `body` threw its own error.
    public static func withDatalessMaterialization<T>(_ body: () throws -> T) throws -> T {
        try withDatalessMaterialization(getPolicy: getiopolicy_np, setPolicy: setiopolicy_np, body)
    }

    /// `getPolicy` and `setPolicy` are test seams for the two policy calls.
    static func withDatalessMaterialization<T>(
        getPolicy: (Int32, Int32) -> Int32,
        setPolicy: (Int32, Int32, Int32) -> Int32,
        _ body: () throws -> T
    ) throws -> T {
        let type = IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES
        let previous = getPolicy(type, IOPOL_SCOPE_THREAD)
        guard previous >= 0 else {
            throw MacAdapterError.io(operation: "read thread materialization policy", code: errno)
        }
        guard setPolicy(type, IOPOL_SCOPE_THREAD, IOPOL_MATERIALIZE_DATALESS_FILES_ON) == 0 else {
            throw MacAdapterError.io(operation: "enable thread materialization", code: errno)
        }
        let result = Result { try body() }
        guard setPolicy(type, IOPOL_SCOPE_THREAD, previous) == 0 else {
            let code = errno
            _ = try result.get()
            throw MacAdapterError.io(operation: "restore thread materialization policy", code: code)
        }
        return try result.get()
    }

    public func resolveRoot(
        atPath path: String,
        fileProviderManaged: Bool? = nil,
        metric: ScanMetric? = nil
    ) throws -> ResolvedMacRoot {
        // Root selection may legitimately contain symlinks in ancestor path
        // components (for example /var -> /private/var). O_NOFOLLOW protects
        // the selected object itself; descendants use descriptor authority.
        // The kind is checked before the open: opening a FIFO for reading
        // blocks until a writer opens it, and a device must not be opened.
        var selected = stat()
        guard lstat(path, &selected) == 0 else { throw rootError(errno) }
        switch selected.st_mode & S_IFMT {
        case S_IFDIR: break
        case S_IFLNK: throw MacAdapterError.invalidRoot
        default: throw MacAdapterError.unsupportedRootKind
        }
        // O_DIRECTORY and O_NONBLOCK keep the open from blocking if the root
        // is replaced after the check.
        let descriptor = open(path, O_RDONLY | O_DIRECTORY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else { throw rootError(errno) }

        do {
            let status = try fileStatus(descriptor: descriptor)
            let identity = identity(from: status)
            let scope = volumeScope(from: status)
            let rootURL = URL(fileURLWithPath: path)
            let localVolumeSource = localVolumeSource(descriptor: descriptor)
            // A folder rescanned for a result is measured as that result was.
            let scanSource = metric == .allocatedBytes ? .localAllocated : classifyRoot(MacRootClassificationEvidence(
                volumeIsLocal: localVolumeSource != nil,
                isFileProviderManaged: metric == .providerReportedBytes || fileProviderManaged
                    ?? FileManager.default.isUbiquitousItem(at: rootURL)
            ))
            let cloneSupported = cloneMappingSupported(descriptor: descriptor)
            let rootAttributes = Self.withNullTerminatedName([46]) { name in
                extendedAttributes(
                    parentDescriptor: descriptor,
                    name: name,
                    kind: .directory,
                    includeCloneMetadata: cloneSupported,
                    includeLogicalSize: scanSource != .localAllocated
                )
            }
            let rootBytes = reportedBytes(
                source: scanSource,
                kind: .directory,
                attributes: rootAttributes,
                status: status,
                descriptor: descriptor
            )
            let rootStorageIdentity = resolveStorageIdentity(
                scope: scope,
                objectID: rootAttributes.fileID ?? identity.object,
                cloneMappingSupported: cloneSupported,
                cloneID: rootAttributes.cloneID,
                cloneReferenceCount: rootAttributes.cloneReferenceCount,
                sharesAllBlocks: rootAttributes.sharesAllBlocks,
                hardLinkRequired: true
            )
            let rootDescriptor = dup(descriptor)
            guard rootDescriptor >= 0 else {
                throw MacAdapterError.io(operation: "dup root descriptor", code: errno)
            }
            let lease = RootDescriptorLease(
                descriptor: rootDescriptor,
                scope: scope,
                cloneMappingSupported: cloneSupported,
                scanSource: scanSource
            )
            let handle = MacDirectoryHandle(
                descriptor: descriptor,
                rootLease: lease,
                path: nil,
                identity: identity,
                scope: scope
            )
            let displayName = (try? rootURL.resourceValues(forKeys: [.localizedNameKey]).localizedName)
                ?? rootURL.lastPathComponent
            let standardizedPath = rootURL.standardizedFileURL.path
            let isVolumeRoot = isMountedRoot(descriptor: descriptor, status: status)
                && !standardizedPath.hasPrefix("/System/Volumes/")
            let rootIsPackage = isPackage(descriptor: descriptor, expectedIdentity: identity)
            var rootFlags: MacEntryFlags = []
            if rootIsPackage { rootFlags.insert(.package) }
            if (status.st_flags & UInt32(SF_DATALESS)) != 0 { rootFlags.insert(.dataless) }
            return ResolvedMacRoot(
                metadata: MacRootMetadata(
                    displayName: displayName.isEmpty ? path : displayName,
                    kind: rootIsPackage ? .packageDirectory : .directory,
                    scope: scope,
                    objectID: identity.object,
                    reportedBytes: rootBytes,
                    storageIdentity: rootStorageIdentity,
                    flags: rootFlags,
                    cloneMappingSupported: cloneSupported,
                    isVolumeRoot: isVolumeRoot,
                    scanSource: scanSource
                ),
                directory: handle,
                localVolumeSource: localVolumeSource
            )
        } catch {
            close(descriptor)
            throw error
        }
    }

    public func enumerate(
        _ directory: MacDirectoryHandle,
        linkPolicy: LinkPolicy = .doNotFollow,
        mountPolicy: MountPolicy = .stayInRootScope
    ) throws -> MacDirectoryEnumeration<MacEntry> {
        let listed = try enumerate(directory, linkPolicy: linkPolicy, mountPolicy: mountPolicy) { names, pending in
            Self.packedEntries(&names, &pending) { $0 }
        }
        return MacDirectoryEnumeration(
            entries: listed.entries,
            issues: listed.issues,
            stageTimings: listed.stageTimings
        )
    }

    /// A folder's entries as `pack` made them, with its issues and timings.
    typealias Listed<Entries> = (
        entries: Entries,
        issues: [MacEntryIssue],
        stageTimings: TraversalStageTimings
    )

    /// Lists `directory` as above, then makes the folder's entries with
    /// `pack` from its gathered names and pending entries: an exactly sized
    /// array (`packedEntries`), or a listing lent to the scanner.
    /// A folder that lists no entries is packed from empty names and none
    /// pending.
    func enumerate<Entries>(
        _ directory: MacDirectoryHandle,
        linkPolicy: LinkPolicy,
        mountPolicy: MountPolicy,
        streams: Bool = false,
        deliver: (inout PackedNameScratch, inout [MacEntry]) -> Void = { _, _ in },
        pack: (inout PackedNameScratch, inout [MacEntry]) -> Entries
    ) throws -> Listed<Entries> {
        // With attribution on, the listing counts into a sample in the frame,
        // recorded once at its end. Without it, none is made.
        guard let scannerAttribution else {
            return try list(
                directory,
                linkPolicy: linkPolicy,
                mountPolicy: mountPolicy,
                attribution: nil,
                streams: streams,
                deliver: deliver,
                pack: pack
            )
        }
        return try scannerAttribution.withSample { attribution in
            try list(
                directory,
                linkPolicy: linkPolicy,
                mountPolicy: mountPolicy,
                attribution: attribution,
                streams: streams,
                deliver: deliver,
                pack: pack
            )
        }
    }

    private func list<Entries>(
        _ directory: MacDirectoryHandle,
        linkPolicy: LinkPolicy,
        mountPolicy: MountPolicy,
        attribution: UnsafeMutablePointer<MacScannerAttributionSnapshot>?,
        streams: Bool,
        deliver: (inout PackedNameScratch, inout [MacEntry]) -> Void,
        pack: (inout PackedNameScratch, inout [MacEntry]) -> Entries
    ) throws -> Listed<Entries> {
        attribution?.pointee.directoryCount &+= 1
        // The listing is not timed here: the scanner times it, for a scan
        // that measures its stages, so its enumeration time is zero on every
        // path below.
        let activeDescriptor: Int32
        if let attribution {
            activeDescriptor = try attribution.measure(
                \.directoryReopenAndValidationNanoseconds
            ) {
                let descriptor = try reopen(directory)
                do {
                    try validate(directory, descriptor: descriptor)
                    return descriptor
                } catch {
                    close(descriptor)
                    throw error
                }
            }
        } else {
            activeDescriptor = try reopen(directory)
            do {
                try validate(directory, descriptor: activeDescriptor)
            } catch {
                close(activeDescriptor)
                throw error
            }
        }
        defer { close(activeDescriptor) }
        if directoryEnumerationStrategy == .bulkWithEstablishedFallback,
           let bulk = bulkEnumeration(
               directory,
               descriptor: activeDescriptor,
               linkPolicy: linkPolicy,
               mountPolicy: mountPolicy,
               attribution: attribution,
               streams: streams,
               deliver: deliver,
               pack: pack
           ) {
            return bulk
        }
        if directoryEnumerationStrategy == .bulkWithEstablishedFallback {
            attribution?.pointee.bulkFallbackDirectoryCount &+= 1
        }

        return try establishedEnumeration(
            directory,
            descriptor: activeDescriptor,
            linkPolicy: linkPolicy,
            mountPolicy: mountPolicy,
            attribution: attribution,
            streams: streams,
            deliver: deliver,
            pack: pack
        )
    }

    private func establishedEnumeration<Entries>(
        _ directory: MacDirectoryHandle,
        descriptor activeDescriptor: Int32,
        linkPolicy: LinkPolicy,
        mountPolicy: MountPolicy,
        attribution: UnsafeMutablePointer<MacScannerAttributionSnapshot>?,
        streams: Bool,
        deliver: (inout PackedNameScratch, inout [MacEntry]) -> Void,
        pack: (inout PackedNameScratch, inout [MacEntry]) -> Entries
    ) throws -> Listed<Entries> {
        let clock = ContinuousClock()
        var metadataDuration: Duration = .zero
        // dup(2) shares the directory offset and would make a second
        // enumeration start at EOF. Opening "." creates an independent open
        // file description while remaining descriptor-relative.
        let duplicate = openat(
            activeDescriptor,
            ".",
            O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY
        )
        guard duplicate >= 0 else {
            if errno == EDEADLK {
                var noNames = PackedNameScratch()
                var noEntries: [MacEntry] = []
                return (
                    pack(&noNames, &noEntries),
                    [.materializationRequired],
                    TraversalStageTimings(directoryEnumeration: .zero, adapterMetadata: .zero)
                )
            }
            throw MacAdapterError.io(operation: "duplicate directory descriptor", code: errno)
        }
        guard let stream = fdopendir(duplicate) else {
            let code = errno
            close(duplicate)
            throw MacAdapterError.io(operation: "open directory stream", code: code)
        }
        defer { closedir(stream) }
        // The folder's names go into pooled scratch, then one buffer;
        // the bulk buffer is not allocated for this path.
        var (storage, records, nameScratch, pending) = bulkBuffers.checkOut()
            ?? ([], [], PackedNameScratch(), [])
        defer {
            // Emptied in place: a listing that ends without packing, when
            // cancelled, copies no names. A folder wider than the limit gives
            // up its storage.
            let keeps = pending.count <= pooledEntryLimit
            nameScratch.removeAll(keepingCapacity: keeps)
            pending.removeAll(keepingCapacity: keeps)
            bulkBuffers.checkIn((storage, records, nameScratch, pending))
        }

        var directoryIssues: [MacEntryIssue] = []
        errno = 0
        while let dirEntry = readdir(stream) {
            // A huge folder is enumerated in one call; a cancelled scan
            // discards whatever this returns, so stop between entries.
            if pending.count & 0xFF == 0xFF, Task.isCancelled { throw CancellationError() }
            let nameBytes = rawNameView(dirEntry)
            if Self.isDotName(nameBytes) { continue }
            attribution?.pointee.rawNameCopyAllocationCount &+= 1
            attribution?.pointee.rawNameCopyBytes &+= UInt64(nameBytes.count)
            let span = nameScratch.append(nameBytes)
            let metadataStartedAt = splitsStageTimings ? clock.now : nil
            let entry: MacEntry
            if let attribution {
                entry = attribution.measure(\.inspectionNanoseconds) {
                    attribution.pointee.inspectionCount &+= 1
                    attribution.pointee.fallbackInspectionCount &+= 1
                    return attribution.measure(\.fallbackInspectionNanoseconds) {
                        inspect(
                            nameBytes,
                            span: span,
                            in: directory,
                            parentDescriptor: activeDescriptor,
                            linkPolicy: linkPolicy,
                            mountPolicy: mountPolicy
                        )
                    }
                }
            } else {
                entry = inspect(
                    nameBytes,
                    span: span,
                    in: directory,
                    parentDescriptor: activeDescriptor,
                    linkPolicy: linkPolicy,
                    mountPolicy: mountPolicy
                )
            }
            if let metadataStartedAt { metadataDuration += metadataStartedAt.duration(to: clock.now) }
            pending.append(entry)
            // A streaming listing sends each full block with its names
            // through `deliver`, which empties both.
            if streams, pending.count == pooledEntryLimit { deliver(&nameScratch, &pending) }
            errno = 0
        }
        if errno != 0 { directoryIssues.append(issue(for: errno)) }
        let entries = pack(&nameScratch, &pending)
        return (
            entries,
            directoryIssues,
            TraversalStageTimings(directoryEnumeration: .zero, adapterMetadata: metadataDuration)
        )
    }

    private func bulkEnumeration<Entries>(
        _ directory: MacDirectoryHandle,
        descriptor: Int32,
        linkPolicy: LinkPolicy,
        mountPolicy: MountPolicy,
        attribution: UnsafeMutablePointer<MacScannerAttributionSnapshot>?,
        streams: Bool,
        deliver: (inout PackedNameScratch, inout [MacEntry]) -> Void,
        pack: (inout PackedNameScratch, inout [MacEntry]) -> Entries
    ) -> Listed<Entries>? {
        let clock = ContinuousClock()
        var metadataDuration: Duration = .zero
        var bulkMeasurement = BulkMeasurementAccumulator()
        defer { finderInfoBulkMeasurements?.record(bulkMeasurement.measurement) }
        attribution?.pointee.bulkAttemptCount &+= 1
        // Never advance the root lease's shared offset: the root is reopened as
        // a dup of it, so it is listed through an independent open. Any other
        // folder was reopened for this listing alone and is read through that
        // descriptor. The established fallback opens "." itself, so
        // it starts at offset zero if bulk iteration fails after returning one
        // or more batches.
        let isRoot = directory.path == nil
        let iterationDescriptor = isRoot ? openat(
            descriptor,
            ".",
            O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY
        ) : descriptor
        guard iterationDescriptor >= 0 else { return nil }
        defer { if isRoot { close(iterationDescriptor) } }
        var list = bulkAttributeList(
            includeCloneMetadata: directory.rootLease.cloneMappingSupported,
            includeLogicalSize: directory.rootLease.scanSource != .localAllocated,
            includeFinderInfo: includeFinderInfoInBulkRecords
        )
        let includeLogicalSize = directory.rootLease.scanSource != .localAllocated
        // UInt64 storage gives every record the 8-byte alignment required by
        // getattrlistbulk while keeping the working set bounded per worker.
        attribution?.pointee.bulkBufferCheckoutCount &+= 1
        scannerAttribution?.checkOutBulkBuffer()
        defer { scannerAttribution?.checkInBulkBuffer() }
        var (storage, records, nameScratch, pending) = bulkBuffers.checkOut()
            ?? ([], [], PackedNameScratch(), [])
        if storage.isEmpty {
            attribution?.pointee.bulkBufferAllocationCount &+= 1
            attribution?.pointee.bulkBufferAllocationBytes &+= 65_536
            storage = [UInt64](repeating: 0, count: 8_192)
        }
        // Whether a block went to the scanner, which then holds its entries.
        // A bulk failure after that ends the listing with what it
        // has and an issue, since the established listing would list those
        // entries again.
        // simplified: a wide folder whose bulk listing fails partway is
        // incomplete, with an I/O issue, where it was listed again by the
        // established listing. Upgrade path: resume the established listing
        // after the entries already sent.
        var delivered = false
        func ended(code: Int32) -> Listed<Entries> {
            (
                pack(&nameScratch, &pending),
                [.recoverableIO(code: code)],
                TraversalStageTimings(directoryEnumeration: .zero, adapterMetadata: metadataDuration)
            )
        }
        defer {
            // The containers go back empty, keeping no name of this folder.
            records.removeAll(keepingCapacity: true)
            // Emptied in place: a listing that ends without packing, when
            // cancelled or falling back, copies no names. A folder wider than
            // the limit gives up its storage.
            let keeps = pending.count <= pooledEntryLimit
            nameScratch.removeAll(keepingCapacity: keeps)
            pending.removeAll(keepingCapacity: keeps)
            bulkBuffers.checkIn((storage, records, nameScratch, pending))
        }

        while true {
            // A cancelled scan discards this result; stop between batches
            // without falling back to readdir.
            if Task.isCancelled {
                var noNames = PackedNameScratch()
                var noEntries: [MacEntry] = []
                return (
                    pack(&noNames, &noEntries),
                    [],
                    TraversalStageTimings(directoryEnumeration: .zero, adapterMetadata: metadataDuration)
                )
            }
            let callStartedAt = splitsStageTimings ? clock.now : nil
            bulkMeasurement.bulkCalls += 1
            attribution?.pointee.bulkCallCount &+= 1
            // No FSOPT_PACK_INVAL_ATTRS: the decoder reads only the returned
            // attributes, so an invalid one must not keep a slot.
            let count: Int32
            if let attribution {
                count = attribution.measure(\.bulkSyscallNanoseconds) {
                    storage.withUnsafeMutableBytes { bytes in
                        bulkAttributeReader(
                            iterationDescriptor,
                            &list,
                            bytes.baseAddress,
                            bytes.count,
                            UInt64(FSOPT_ATTR_CMN_EXTENDED)
                        )
                    }
                }
            } else {
                count = storage.withUnsafeMutableBytes { bytes in
                    bulkAttributeReader(
                        iterationDescriptor,
                        &list,
                        bytes.baseAddress,
                        bytes.count,
                        UInt64(FSOPT_ATTR_CMN_EXTENDED)
                    )
                }
            }
            if let callStartedAt { metadataDuration += callStartedAt.duration(to: clock.now) }
            guard count >= 0 else {
                let code = errno
                guard delivered else { return nil }
                return ended(code: code)
            }
            if count == 0 { break }

            let decoded: Bool
            if let attribution {
                decoded = attribution.measure(\.bulkDecodeNanoseconds) {
                    storage.withUnsafeBytes { bytes in
                        decodeBulkRecords(
                            bytes,
                            count: Int(count),
                            requireLogicalSize: includeLogicalSize,
                            includeFinderInfo: includeFinderInfoInBulkRecords,
                            into: &records
                        )
                    }
                }
            } else {
                decoded = storage.withUnsafeBytes { bytes in
                    decodeBulkRecords(
                        bytes,
                        count: Int(count),
                        requireLogicalSize: includeLogicalSize,
                        includeFinderInfo: includeFinderInfoInBulkRecords,
                        into: &records
                    )
                }
            }
            guard decoded else {
                guard delivered else { return nil }
                return ended(code: EIO)
            }
            // A record's name is read in place from the bulk buffer, which the
            // next call refills, and copied once into the folder's names.
            storage.withUnsafeBytes { bulkBytes in
                for record in records {
                    attribution?.pointee.bulkRecordCount &+= 1
                    attribution?.pointee.bulkRecordBytes &+= UInt64(record.recordBytes)
                    attribution?.pointee.rawNameCopyAllocationCount &+= 1
                    attribution?.pointee.rawNameCopyBytes &+= UInt64(record.name.count)
                    bulkMeasurement.records += 1
                    bulkMeasurement.recordBytes += UInt64(record.recordBytes)
                    if record.finderInfoAvailable {
                        bulkMeasurement.finderInfoRecords += 1
                    }
                    let nameBytes = UnsafeRawBufferPointer(rebasing: bulkBytes[record.name])
                    if Self.isDotName(nameBytes) { continue }
                    let span = nameScratch.append(nameBytes)
                    let inspectStartedAt = splitsStageTimings ? clock.now : nil
                    let entry: MacEntry
                    if let attribution {
                        entry = attribution.measure(\.inspectionNanoseconds) {
                            attribution.pointee.inspectionCount &+= 1
                            if record.metadata == nil {
                                attribution.pointee.fallbackInspectionCount &+= 1
                                return attribution.measure(\.fallbackInspectionNanoseconds) {
                                    inspect(
                                        nameBytes,
                                        span: span,
                                        in: directory,
                                        parentDescriptor: descriptor,
                                        linkPolicy: linkPolicy,
                                        mountPolicy: mountPolicy,
                                        prefetchedMetadata: nil
                                    )
                                }
                            }
                            return inspect(
                                nameBytes,
                                span: span,
                                in: directory,
                                parentDescriptor: descriptor,
                                linkPolicy: linkPolicy,
                                mountPolicy: mountPolicy,
                                prefetchedMetadata: record.metadata
                            )
                        }
                    } else {
                        entry = inspect(
                            nameBytes,
                            span: span,
                            in: directory,
                            parentDescriptor: descriptor,
                            linkPolicy: linkPolicy,
                            mountPolicy: mountPolicy,
                            prefetchedMetadata: record.metadata
                        )
                    }
                    pending.append(entry)
                    if let inspectStartedAt { metadataDuration += inspectStartedAt.duration(to: clock.now) }
                    // As in the established listing.
                    if streams, pending.count == pooledEntryLimit {
                        deliver(&nameScratch, &pending)
                        delivered = true
                    }
                    if let status = record.metadata?.status,
                       nodeKind(mode: status.st_mode) == .directory {
                        bulkMeasurement.directoryRecords += 1
                        if record.finderInfoAvailable {
                            bulkMeasurement.directoryFinderInfoRecords += 1
                        }
                        if record.finderBundleFlag {
                            bulkMeasurement.directoryBundleFlags += 1
                        }
                        let oraclePositive = entry.kind == .packageDirectory
                        if oraclePositive {
                            bulkMeasurement.oraclePositiveDirectories += 1
                        }
                        if record.finderBundleFlag && oraclePositive {
                            bulkMeasurement.bundleFlagTruePositives += 1
                        } else if record.finderBundleFlag {
                            bulkMeasurement.bundleFlagFalsePositives += 1
                        } else if oraclePositive {
                            bulkMeasurement.oraclePositivesWithoutBundleFlag += 1
                        }
                    }
                }
            }
        }

        let entries = pack(&nameScratch, &pending)
        bulkMeasurement.completed = true
        attribution?.pointee.bulkCompletedCount &+= 1
        return (
            entries,
            [],
            TraversalStageTimings(directoryEnumeration: .zero, adapterMetadata: metadataDuration)
        )
    }

    /// Reads clone attributes through the same descriptor-relative decoder and
    /// all-gates-required identity resolver used by ordinary traversal.
    public func cloneEvidence(
        forEntryNamed name: String,
        in root: ResolvedMacRoot
    ) throws -> MacCloneEvidence {
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/") else {
            throw MacAdapterError.io(operation: "invalid clone evidence name", code: EINVAL)
        }
        let attributes = name.withCString { component in
            extendedAttributes(
                parentDescriptor: root.directory.descriptor,
                name: component,
                kind: .regularFile,
                includeCloneMetadata: root.metadata.cloneMappingSupported
            )
        }
        var status = stat()
        let result = name.withCString {
            fstatat(root.directory.descriptor, $0, &status, AT_SYMLINK_NOFOLLOW)
        }
        guard result == 0 else {
            throw MacAdapterError.io(operation: "stat clone evidence entry", code: errno)
        }
        guard (status.st_mode & S_IFMT) == S_IFREG else {
            throw MacAdapterError.unsupportedRootKind
        }
        let objectID = attributes.fileID ?? UInt64(status.st_ino)
        return MacCloneEvidence(
            cloneMappingSupported: root.metadata.cloneMappingSupported,
            objectID: objectID,
            allocatedBytes: attributes.allocatedBytes,
            cloneID: attributes.cloneID,
            cloneReferenceCount: attributes.cloneReferenceCount,
            sharesAllBlocks: attributes.sharesAllBlocks,
            storageIdentity: resolveStorageIdentity(
                scope: root.metadata.scope,
                objectID: objectID,
                cloneMappingSupported: root.metadata.cloneMappingSupported,
                cloneID: attributes.cloneID,
                cloneReferenceCount: attributes.cloneReferenceCount,
                sharesAllBlocks: attributes.sharesAllBlocks,
                hardLinkRequired: status.st_nlink > 1
            )
        )
    }

    /// `nameBytes` is the entry's raw name, read in place, and `span` its
    /// place in the folder's names.
    private func inspect(
        _ nameBytes: UnsafeRawBufferPointer,
        span: NameSpan,
        in parent: MacDirectoryHandle,
        parentDescriptor: Int32,
        linkPolicy: LinkPolicy,
        mountPolicy: MountPolicy,
        prefetchedMetadata: AtomicEntryMetadata? = nil
    ) -> MacEntry {
        // The folder's buffer replaces the empty one once it is packed.
        let packedName = DiscoveredName(packed: [], span: span)
        return Self.withNullTerminatedName(nameBytes) { name in
            let atomicMetadata = prefetchedMetadata
                ?? (entryMetadataStrategy == .atomicWithEstablishedFallback
                ? atomicEntryMetadata(
                    parentDescriptor: parentDescriptor,
                    name: name,
                    includeCloneMetadata: parent.rootLease.cloneMappingSupported,
                    includeLogicalSize: parent.rootLease.scanSource != .localAllocated
                )
                : nil)
            var status: stat
            if let atomicMetadata {
                status = atomicMetadata.status
            } else {
                status = stat()
                guard fstatat(parentDescriptor, name, &status, AT_SYMLINK_NOFOLLOW) == 0 else {
                    let entryIssue = issue(for: errno)
                    return MacEntry(
                        name: packedName,
                        kind: .other,
                        reportedBytes: nil,
                        storageIdentity: nil,
                        inspectionIdentity: nil,
                        flags: [],
                        issues: [entryIssue],
                        directory: nil
                    )
                }
            }

            let originalKind = nodeKind(mode: status.st_mode)
            var kind = originalKind
            var flags: MacEntryFlags = []
            if parent.rootLease.scanSource != .localAllocated { flags.insert(.nonLocal) }
            var issues: [MacEntryIssue] = []
            if (status.st_flags & UInt32(SF_DATALESS)) != 0 { flags.insert(.dataless) }

            let entryIdentity = identity(from: status)
            let isFirmlink = (status.st_flags & UInt32(SF_FIRMLINK)) != 0
            let entryScope = entryIdentity.device == parent.identity.device || isFirmlink
                ? parent.scope
                : volumeScope(from: status)
            let isMountPoint = entryScope != parent.scope && originalKind == .directory
            let isOutsideRootScope = entryScope != parent.rootLease.scope && originalKind == .directory
            if isMountPoint { flags.insert(.mountPoint) }

            var child: MacDirectoryHandle?
            if originalKind == .directory {
                if isOutsideRootScope && mountPolicy == .stayInRootScope {
                    issues.append(.mountBoundary)
                } else {
                    child = openDirectory(
                        name: name,
                        bytes: nameBytes,
                        status: status,
                        scope: entryScope,
                        parent: parent,
                        parentDescriptor: parentDescriptor
                    )
                    if child == nil { issues.append(issue(for: errno)) }
                }
            } else if originalKind == .symbolicLink && linkPolicy == .followWithinRoot {
                switch openFollowedDirectory(
                    nameBytes: nameBytes,
                    parent: parent,
                    mountPolicy: mountPolicy
                ) {
                case let .success(handle):
                    child = handle
                    kind = .symbolicLink
                    flags.insert(.followedSymbolicLink)
                case let .failure(entryIssue):
                    issues.append(entryIssue)
                }
            }
            defer { child?.releaseDescriptor() }

            if originalKind == .directory,
               isPackage(descriptor: child?.descriptor, expectedIdentity: child?.identity) {
                kind = .packageDirectory
                flags.insert(.package)
            }

            let attributes = atomicMetadata?.attributes ?? extendedAttributes(
                    parentDescriptor: parentDescriptor,
                    name: name,
                    kind: originalKind,
                    includeCloneMetadata: parent.rootLease.cloneMappingSupported,
                    includeLogicalSize: parent.rootLease.scanSource != .localAllocated
                )
            let identityIsStable: Bool
            var validationError: Int32?
            if atomicMetadata != nil {
                identityIsStable = true
            } else if let deviceID = attributes.deviceID, let fileID = attributes.fileID {
                identityIsStable = FileIdentity(
                    device: unsignedDeviceID(deviceID),
                    object: fileID
                ) == entryIdentity
            } else {
                var validationStatus = stat()
                let validationResult = fstatat(
                    parentDescriptor,
                    name,
                    &validationStatus,
                    AT_SYMLINK_NOFOLLOW
                )
                validationError = validationResult == 0 ? nil : errno
                identityIsStable = validationResult == 0
                    && identity(from: validationStatus) == entryIdentity
                    && (attributes.fileID == nil || attributes.fileID == entryIdentity.object)
            }
            if !identityIsStable {
                child = nil
                issues.append(validationError.map(issue(for:)) ?? .replaced)
            }

            let boundaryHasNoRootScopeMetadata = isOutsideRootScope && mountPolicy == .stayInRootScope
            let reportedBytes: UInt64? = identityIsStable && !boundaryHasNoRootScopeMetadata
                ? reportedBytes(
                    source: parent.rootLease.scanSource,
                    kind: originalKind,
                    attributes: attributes,
                    status: status,
                    descriptor: child?.descriptor
                )
                : nil
            if reportedBytes == nil && !boundaryHasNoRootScopeMetadata && identityIsStable {
                issues.append(parent.rootLease.scanSource == .localAllocated
                    ? .metadataUnavailable
                    : .providerSizeOmitted)
            }

            let storageIdentity = identityIsStable ? resolveStorageIdentity(
                scope: entryScope,
                objectID: attributes.fileID ?? entryIdentity.object,
                cloneMappingSupported: parent.rootLease.cloneMappingSupported,
                cloneID: attributes.cloneID,
                cloneReferenceCount: attributes.cloneReferenceCount,
                sharesAllBlocks: attributes.sharesAllBlocks,
                hardLinkRequired: originalKind.isContainer || status.st_nlink > 1
            ) : nil
            if case .fullClone = storageIdentity {
                flags.insert(.cloneMetadataAvailable)
            }

            return MacEntry(
                name: packedName,
                kind: kind,
                reportedBytes: reportedBytes,
                storageIdentity: storageIdentity,
                inspectionIdentity: identityIsStable ? AdapterInspectionIdentity(
                    high: entryIdentity.device,
                    low: entryIdentity.object
                ) : nil,
                flags: flags,
                issues: issues,
                directory: child
            )
        }
    }

    private func openDirectory(
        name: UnsafePointer<CChar>,
        bytes: UnsafeRawBufferPointer,
        status: stat,
        scope: VolumeScopeID,
        parent: MacDirectoryHandle,
        parentDescriptor: Int32
    ) -> MacDirectoryHandle? {
        let descriptor = openat(
            parentDescriptor,
            name,
            O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY
        )
        guard descriptor >= 0 else { return nil }
        var openedStatus = stat()
        guard fstat(descriptor, &openedStatus) == 0,
              identity(from: openedStatus) == identity(from: status) else {
            errno = ESTALE
            close(descriptor)
            return nil
        }
        // A folder beneath a followed link has that link on its path, so it is
        // reopened as the link was: following links, confined beneath the root,
        // then checked against the identity recorded here.
        // simplified: that reopen is one open of the whole path, so a folder
        // whose path beneath a followed link exceeds MAXPATHLEN fails to list.
        // Upgrade path: reopen the followed prefix, then the rest in segments.
        return MacDirectoryHandle(
            descriptor: descriptor,
            rootLease: parent.rootLease,
            path: MacRelativePath.make(parent: parent.path, name: bytes),
            identity: identity(from: openedStatus),
            scope: scope,
            reopenPolicy: parent.reopenPolicy,
            scan: parent.scan
        )
    }

    private func openFollowedDirectory(
        nameBytes: UnsafeRawBufferPointer,
        parent: MacDirectoryHandle,
        mountPolicy: MountPolicy
    ) -> Result<MacDirectoryHandle?, MacEntryIssue> {
        MacRelativePath.withNullTerminated(parent.path, appending: nameBytes) { path in
            // O_DIRECTORY refuses a FIFO or device target before opening it,
            // so a link to a FIFO cannot block the scan; O_NONBLOCK covers the rest.
            let descriptor = openat(
                parent.rootLease.descriptor,
                path,
                O_RDONLY | O_DIRECTORY | O_NONBLOCK | O_CLOEXEC | O_RESOLVE_BENEATH
            )
            guard descriptor >= 0 else {
                let code = errno
                if code == EXDEV || code == EACCES || code == ENOTCAPABLE {
                    return .failure(.targetOutsideRoot)
                }
                if code == ENOENT { return .failure(.brokenSymbolicLink) }
                if code == ENOTDIR { return .success(nil) }
                return .failure(issue(for: code))
            }
            do {
                let status = try fileStatus(descriptor: descriptor)
                guard nodeKind(mode: status.st_mode) == .directory else {
                    close(descriptor)
                    return .success(nil)
                }
                let scope = (parent.path?.first).map { first in
                    first.withName { resolvedTargetScope(status: status, firstComponent: $0, parent: parent) }
                } ?? resolvedTargetScope(status: status, firstComponent: nameBytes, parent: parent)
                if scope != parent.rootLease.scope && mountPolicy == .stayInRootScope {
                    close(descriptor)
                    return .failure(.mountBoundary)
                }
                return .success(MacDirectoryHandle(
                    descriptor: descriptor,
                    rootLease: parent.rootLease,
                    path: MacRelativePath.make(parent: parent.path, name: nameBytes),
                    identity: identity(from: status),
                    scope: scope,
                    reopenPolicy: .followBeneathRoot,
                    scan: parent.scan
                ))
            } catch {
                close(descriptor)
                return .failure(.recoverableIO(code: errno))
            }
        }
    }

    private func validate(_ directory: MacDirectoryHandle, descriptor: Int32) throws {
        // The root folder is reopened as a dup of the root lease, the open
        // file resolveRoot read its identity from, so its check could fail
        // only if the call did.
        guard directory.path != nil else { return }
        let current = try fileStatus(descriptor: descriptor)
        guard identity(from: current) == directory.identity else {
            throw MacAdapterError.io(operation: "directory identity changed", code: ESTALE)
        }
    }

    /// Reacquires traversal authority without retaining one descriptor for every
    /// queued directory. The single-path open is the common local-filesystem
    /// path. A path too long for one open is reopened in segments that each
    /// fit; any other failure, or a failed segment, falls back to the
    /// established component walk so an unsupported flag combination or a
    /// filesystem-specific behavior cannot weaken compatibility.
    func reopen(
        _ directory: MacDirectoryHandle,
        singlePathOpen: ((Int32, [UInt8]) -> Int32)? = nil
    ) throws -> Int32 {
        guard let relativePath = directory.path else {
            let descriptor = dup(directory.rootLease.descriptor)
            guard descriptor >= 0 else {
                throw MacAdapterError.io(operation: "duplicate root descriptor", code: errno)
            }
            return descriptor
        }

        switch directory.reopenPolicy {
        case .noFollowComponents:
            let (singlePathDescriptor, singlePathError) = MacRelativePath.withNullTerminated(
                relativePath
            ) { path in
                if let singlePathOpen {
                    let descriptor = singlePathOpen(
                        directory.rootLease.descriptor,
                        Array(UnsafeRawBufferPointer(start: path, count: strlen(path)))
                    )
                    return (descriptor, errno)
                }
                return (openat(
                    directory.rootLease.descriptor,
                    path,
                    Self.noFollowBeneathFlags
                ), errno)
            }
            if singlePathDescriptor >= 0 { return singlePathDescriptor }
            // Past about 512 levels the path no longer fits in one open. The
            // component walk then costs an open per ancestor, each slower the
            // deeper it starts, so open as few segments as fit.
            if singlePathError == ENAMETOOLONG, let descriptor = reopenInSegments(directory) {
                return descriptor
            }

            return try reopenByComponents(relativePath, rootLease: directory.rootLease)
        case .followBeneathRoot:
            let descriptor = MacRelativePath.withNullTerminated(relativePath) { path in
                openat(
                    directory.rootLease.descriptor,
                    path,
                    O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_RESOLVE_BENEATH
                )
            }
            guard descriptor >= 0 else {
                throw MacAdapterError.io(operation: "reopen followed directory", code: errno)
            }
            return descriptor
        }
    }

    static let noFollowBeneathFlags = O_RDONLY | O_DIRECTORY | O_CLOEXEC
        | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH

    /// Opens `directory` from the root lease in consecutive relative paths of
    /// at most `MAXPATHLEN - 1` bytes, each with the single-path open's flags
    /// from the previous segment's descriptor. Nil when any segment fails, so
    /// the caller can fall back to the component walk.
    func reopenInSegments(_ directory: MacDirectoryHandle) -> Int32? {
        let limit = Int(MAXPATHLEN) - 1
        var current = dup(directory.rootLease.descriptor)
        guard current >= 0 else { return nil }
        guard let relativePath = directory.path else { return current }
        var segment: [UInt8] = []
        segment.reserveCapacity(limit)
        // Each segment is opened once the next name would not fit in it, and
        // the last at the end. After a failed open nothing more is opened.
        func openSegment() -> Bool {
            let next = Self.withNullTerminatedName(segment) { path in
                openat(current, path, Self.noFollowBeneathFlags)
            }
            close(current)
            current = next
            segment.removeAll(keepingCapacity: true)
            return next >= 0
        }
        var opened = true
        relativePath.forEachName { component in
            guard opened else { return }
            if !segment.isEmpty, segment.count + 1 + component.count > limit {
                opened = openSegment()
                guard opened else { return }
            }
            if !segment.isEmpty { segment.append(47) }
            segment.append(contentsOf: component)
        }
        guard opened, openSegment() else { return nil }
        return current
    }

    private func reopenByComponents(
        _ relativePath: MacRelativePath,
        rootLease: RootDescriptorLease
    ) throws -> Int32 {
        var current = dup(rootLease.descriptor)
        guard current >= 0 else {
            throw MacAdapterError.io(operation: "duplicate root descriptor", code: errno)
        }
        do {
            try relativePath.forEachName { component in
                let next = Self.withNullTerminatedName(component) { name in
                    openat(current, name, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
                }
                guard next >= 0 else {
                    throw MacAdapterError.io(operation: "reopen directory", code: errno)
                }
                close(current)
                current = next
            }
            return current
        } catch {
            close(current)
            throw error
        }
    }
}

extension MacMetadataAdapter {
    struct AttributeValues {
        var allocatedBytes: UInt64?
        var logicalBytes: UInt64?
        var deviceID: dev_t?
        var objectType: fsobj_type_t?
        var fileFlags: UInt32?
        var fileID: UInt64?
        var linkCount: UInt32?
        var directoryMountStatus: UInt32?
        var cloneID: UInt64?
        var cloneReferenceCount: UInt32?
        var sharesAllBlocks = false
    }

    fileprivate struct AtomicEntryMetadata {
        let status: stat
        let attributes: AttributeValues
    }

    /// One enumeration's bulk buffer and decoded-record container.
    fileprivate typealias BulkScratch = (
        buffer: [UInt64],
        records: [BulkEntryRecord],
        names: PackedNameScratch,
        pending: [MacEntry]
    )

    fileprivate struct BulkEntryRecord {
        /// The name's bytes in the bulk buffer, without a trailing NUL, until
        /// the next call refills it.
        let name: Range<Int>
        let metadata: AtomicEntryMetadata?
        let recordBytes: Int
        let finderInfoAvailable: Bool
        let finderBundleFlag: Bool
    }

    private struct BulkMeasurementAccumulator {
        var completed = false
        var bulkCalls: UInt64 = 0
        var records: UInt64 = 0
        var recordBytes: UInt64 = 0
        var directoryRecords: UInt64 = 0
        var finderInfoRecords: UInt64 = 0
        var directoryFinderInfoRecords: UInt64 = 0
        var directoryBundleFlags: UInt64 = 0
        var oraclePositiveDirectories: UInt64 = 0
        var bundleFlagTruePositives: UInt64 = 0
        var bundleFlagFalsePositives: UInt64 = 0
        var oraclePositivesWithoutBundleFlag: UInt64 = 0

        var measurement: FinderInfoBulkMeasurement {
            FinderInfoBulkMeasurement(
                attemptedDirectories: 1,
                completedDirectories: completed ? 1 : 0,
                bulkCalls: bulkCalls,
                records: records,
                recordBytes: recordBytes,
                directoryRecords: directoryRecords,
                finderInfoRecords: finderInfoRecords,
                directoryFinderInfoRecords: directoryFinderInfoRecords,
                directoryBundleFlags: directoryBundleFlags,
                oraclePositiveDirectories: oraclePositiveDirectories,
                bundleFlagTruePositives: bundleFlagTruePositives,
                bundleFlagFalsePositives: bundleFlagFalsePositives,
                oraclePositivesWithoutBundleFlag: oraclePositivesWithoutBundleFlag
            )
        }
    }

    private func bulkAttributeList(
        includeCloneMetadata: Bool,
        includeLogicalSize: Bool,
        includeFinderInfo: Bool
    ) -> attrlist {
        var list = attrlist()
        list.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        list.commonattr = attrgroup_t(ATTR_CMN_RETURNED_ATTRS)
            | attrgroup_t(ATTR_CMN_ERROR)
            | attrgroup_t(ATTR_CMN_NAME)
            | attrgroup_t(ATTR_CMN_DEVID)
            | attrgroup_t(ATTR_CMN_OBJTYPE)
            | attrgroup_t(ATTR_CMN_FLAGS)
            | attrgroup_t(ATTR_CMN_FILEID)
        if includeFinderInfo {
            list.commonattr |= attrgroup_t(ATTR_CMN_FNDRINFO)
        }
        list.dirattr = attrgroup_t(ATTR_DIR_MOUNTSTATUS | ATTR_DIR_ALLOCSIZE)
        list.fileattr = attrgroup_t(ATTR_FILE_LINKCOUNT | ATTR_FILE_ALLOCSIZE)
        if includeLogicalSize {
            list.fileattr |= attrgroup_t(ATTR_FILE_TOTALSIZE)
        }
        if includeCloneMetadata {
            list.forkattr = attrgroup_t(
                ATTR_CMNEXT_CLONEID | ATTR_CMNEXT_EXT_FLAGS | ATTR_CMNEXT_CLONE_REFCNT
            )
        }
        return list
    }

    /// Replaces `records` with the batch's records, reusing its storage;
    /// false when a record cannot be decoded.
    private func decodeBulkRecords(
        _ buffer: UnsafeRawBufferPointer,
        count: Int,
        requireLogicalSize: Bool,
        includeFinderInfo: Bool,
        into records: inout [BulkEntryRecord]
    ) -> Bool {
        records.removeAll(keepingCapacity: true)
        records.reserveCapacity(count)
        var recordStart = 0
        for _ in 0..<count {
            guard recordStart % 8 == 0,
                  recordStart + MemoryLayout<UInt32>.size <= buffer.count else {
                return false
            }
            var lengthCursor = recordStart
            guard let length: UInt32 = readValue(buffer, at: &lengthCursor),
                  length >= MemoryLayout<UInt32>.size else {
                return false
            }
            let recordEnd = recordStart + Int(length)
            guard recordEnd > recordStart, recordEnd <= buffer.count else { return false }
            let record = UnsafeRawBufferPointer(rebasing: buffer[recordStart..<recordEnd])
            guard let decoded = decodeBulkRecord(
                record,
                at: recordStart,
                requireLogicalSize: requireLogicalSize,
                includeFinderInfo: includeFinderInfo
            ) else { return false }
            records.append(decoded)
            recordStart = recordEnd
        }
        return true
    }

    private func decodeBulkRecord(
        _ record: UnsafeRawBufferPointer,
        at recordOffset: Int,
        requireLogicalSize: Bool,
        includeFinderInfo: Bool
    ) -> BulkEntryRecord? {
        var cursor = MemoryLayout<UInt32>.size
        guard let returned: attribute_set_t = readValue(record, at: &cursor),
              returned.commonattr & attrgroup_t(ATTR_CMN_NAME) != 0 else {
            return nil
        }

        var entryError: UInt32 = 0
        if returned.commonattr & attrgroup_t(ATTR_CMN_ERROR) != 0 {
            guard let error: UInt32 = readValue(record, at: &cursor) else { return nil }
            entryError = error
        }

        let referenceAlignment = min(
            MemoryLayout<attrreference_t>.alignment,
            MemoryLayout<UInt32>.alignment
        )
        let referenceOffset = (cursor + referenceAlignment - 1) & ~(referenceAlignment - 1)
        guard let nameReference: attrreference_t = readValue(record, at: &cursor) else {
            return nil
        }
        let nameStart = referenceOffset + Int(nameReference.attr_dataoffset)
        let nameLength = Int(nameReference.attr_length)
        guard nameStart >= 0,
              nameLength > 0,
              nameStart <= record.count,
              nameLength <= record.count - nameStart else {
            return nil
        }
        var nameEnd = nameStart + nameLength
        if record[nameEnd - 1] == 0 { nameEnd -= 1 }
        let nameBytes = record[nameStart..<nameEnd]
        guard !nameBytes.isEmpty, !nameBytes.contains(0), !nameBytes.contains(47) else {
            return nil
        }
        let name = (recordOffset + nameStart) ..< (recordOffset + nameEnd)

        if entryError != 0 {
            return BulkEntryRecord(
                name: name,
                metadata: nil,
                recordBytes: record.count,
                finderInfoAvailable: false,
                finderBundleFlag: false
            )
        }

        var values = AttributeValues()
        var finderInfoAvailable = false
        var finderBundleFlag = false
        if returned.commonattr & attrgroup_t(ATTR_CMN_DEVID) != 0 {
            values.deviceID = readValue(record, at: &cursor)
        }
        if returned.commonattr & attrgroup_t(ATTR_CMN_OBJTYPE) != 0 {
            values.objectType = readValue(record, at: &cursor)
        }
        if includeFinderInfo,
           returned.commonattr & attrgroup_t(ATTR_CMN_FNDRINFO) != 0 {
            cursor = (cursor + 3) & ~3
            guard cursor + 32 <= record.count else { return nil }
            finderInfoAvailable = true
            finderBundleFlag = record[cursor + 8] & 0x20 != 0
            cursor += 32
        }
        if returned.commonattr & attrgroup_t(ATTR_CMN_FLAGS) != 0 {
            values.fileFlags = readValue(record, at: &cursor)
        }
        if returned.commonattr & attrgroup_t(ATTR_CMN_FILEID) != 0 {
            values.fileID = readValue(record, at: &cursor)
        }
        if returned.dirattr & attrgroup_t(ATTR_DIR_MOUNTSTATUS) != 0 {
            values.directoryMountStatus = readValue(record, at: &cursor)
        }
        if returned.dirattr & attrgroup_t(ATTR_DIR_ALLOCSIZE) != 0 {
            values.allocatedBytes = readValue(record, at: &cursor)
        }
        if returned.fileattr & attrgroup_t(ATTR_FILE_LINKCOUNT) != 0 {
            values.linkCount = readValue(record, at: &cursor)
        }
        if returned.fileattr & attrgroup_t(ATTR_FILE_TOTALSIZE) != 0 {
            values.logicalBytes = readValue(record, at: &cursor)
        }
        if returned.fileattr & attrgroup_t(ATTR_FILE_ALLOCSIZE) != 0 {
            values.allocatedBytes = readValue(record, at: &cursor)
        }
        if returned.forkattr & attrgroup_t(ATTR_CMNEXT_CLONEID) != 0 {
            values.cloneID = readValue(record, at: &cursor)
        }
        if returned.forkattr & attrgroup_t(ATTR_CMNEXT_EXT_FLAGS) != 0 {
            let extendedFlags: UInt64? = readValue(record, at: &cursor)
            values.sharesAllBlocks = extendedFlags.map {
                $0 & UInt64(EF_SHARES_ALL_BLOCKS) != 0
            } ?? false
        }
        if returned.forkattr & attrgroup_t(ATTR_CMNEXT_CLONE_REFCNT) != 0 {
            values.cloneReferenceCount = readValue(record, at: &cursor)
        }
        // getattrlistbulk reports a firmlink's own attributes, while the
        // established descriptor-relative lookup supplies the target identity
        // used to unify the startup volume and Data namespace. Preserve that
        // contract by falling back for this small, explicitly marked class.
        if let fileFlags = values.fileFlags,
           fileFlags & UInt32(SF_FIRMLINK) != 0 {
            return BulkEntryRecord(
                name: name,
                metadata: nil,
                recordBytes: record.count,
                finderInfoAvailable: finderInfoAvailable,
                finderBundleFlag: finderBundleFlag
            )
        }
        // Bulk attributes describe the covered directory rather than the
        // mounted root at a mount point. The established lookup is required
        // for the target device/scope identity and boundary policy.
        if let mountStatus = values.directoryMountStatus,
           mountStatus & UInt32(DIR_MNTSTATUS_MNTPOINT) != 0 {
            return BulkEntryRecord(
                name: name,
                metadata: nil,
                recordBytes: record.count,
                finderInfoAvailable: finderInfoAvailable,
                finderBundleFlag: finderBundleFlag
            )
        }
        return BulkEntryRecord(
            name: name,
            metadata: atomicMetadata(
                from: values,
                requireLogicalSize: requireLogicalSize
            ),
            recordBytes: record.count,
            finderInfoAvailable: finderInfoAvailable,
            finderBundleFlag: finderBundleFlag
        )
    }

    private func atomicEntryMetadata(
        parentDescriptor: Int32,
        name: UnsafePointer<CChar>,
        includeCloneMetadata: Bool,
        includeLogicalSize: Bool
    ) -> AtomicEntryMetadata? {
        var list = attrlist()
        list.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        list.commonattr = attrgroup_t(ATTR_CMN_RETURNED_ATTRS)
            | attrgroup_t(ATTR_CMN_DEVID)
            | attrgroup_t(ATTR_CMN_OBJTYPE)
            | attrgroup_t(ATTR_CMN_FLAGS)
            | attrgroup_t(ATTR_CMN_FILEID)
        list.dirattr = attrgroup_t(ATTR_DIR_ALLOCSIZE)
        list.fileattr = attrgroup_t(ATTR_FILE_LINKCOUNT | ATTR_FILE_ALLOCSIZE)
        if includeLogicalSize {
            list.fileattr |= attrgroup_t(ATTR_FILE_TOTALSIZE)
        }
        if includeCloneMetadata {
            list.forkattr = attrgroup_t(
                ATTR_CMNEXT_CLONEID | ATTR_CMNEXT_EXT_FLAGS | ATTR_CMNEXT_CLONE_REFCNT
            )
        }
        let attributes = readAttributes(
            parentDescriptor: parentDescriptor,
            name: name,
            list: &list
        )
        return atomicMetadata(
            from: attributes,
            requireLogicalSize: includeLogicalSize
        )
    }

    private func atomicMetadata(
        from attributes: AttributeValues,
        requireLogicalSize: Bool
    ) -> AtomicEntryMetadata? {
        guard let deviceID = attributes.deviceID,
              let objectType = attributes.objectType,
              let fileFlags = attributes.fileFlags,
              let fileID = attributes.fileID,
              let allocatedBytes = attributes.allocatedBytes,
              let typeMode = mode(for: objectType) else {
            return nil
        }
        let kind = nodeKind(mode: typeMode)
        let linkCount: UInt32
        if kind == .directory {
            linkCount = 1
        } else {
            guard let returnedLinkCount = attributes.linkCount else { return nil }
            linkCount = returnedLinkCount
        }
        if requireLogicalSize && kind != .directory && attributes.logicalBytes == nil {
            return nil
        }
        var status = stat()
        status.st_dev = deviceID
        status.st_ino = ino_t(fileID)
        status.st_mode = typeMode
        status.st_nlink = UInt16(clamping: linkCount)
        status.st_flags = fileFlags
        // A corrupt or synthetic size past Int64.max must not trap.
        status.st_size = off_t(clamping: attributes.logicalBytes ?? 0)
        status.st_blocks = blkcnt_t(allocatedBytes / 512)
        return AtomicEntryMetadata(status: status, attributes: attributes)
    }

    private func mode(for objectType: fsobj_type_t) -> mode_t? {
        switch objectType {
        case VREG.rawValue: mode_t(S_IFREG)
        case VDIR.rawValue: mode_t(S_IFDIR)
        case VLNK.rawValue: mode_t(S_IFLNK)
        case VFIFO.rawValue: mode_t(S_IFIFO)
        case VCHR.rawValue: mode_t(S_IFCHR)
        case VBLK.rawValue: mode_t(S_IFBLK)
        case VSOCK.rawValue: mode_t(S_IFSOCK)
        default: nil
        }
    }

    /// `noFollowAny` refuses a link anywhere on a multi-component `name`.
    func extendedAttributes(
        parentDescriptor: Int32,
        name: UnsafePointer<CChar>,
        kind: NodeKind,
        includeCloneMetadata: Bool,
        includeLogicalSize: Bool = false,
        noFollowAny: Bool = false
    ) -> AttributeValues {
        var list = attrlist()
        list.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        list.commonattr = attrgroup_t(ATTR_CMN_RETURNED_ATTRS)
            | attrgroup_t(ATTR_CMN_DEVID)
            | attrgroup_t(ATTR_CMN_FILEID)
        if kind == .directory { list.dirattr = attrgroup_t(ATTR_DIR_ALLOCSIZE) }
        if kind != .directory { list.fileattr = attrgroup_t(ATTR_FILE_ALLOCSIZE) }
        if includeLogicalSize && kind != .directory {
            list.fileattr |= attrgroup_t(ATTR_FILE_TOTALSIZE)
        }
        if includeCloneMetadata {
            list.forkattr = attrgroup_t(
                ATTR_CMNEXT_CLONEID | ATTR_CMNEXT_EXT_FLAGS | ATTR_CMNEXT_CLONE_REFCNT
            )
        }
        return readAttributes(parentDescriptor: parentDescriptor, name: name, list: &list, noFollowAny: noFollowAny)
    }

    private func readAttributes(
        parentDescriptor: Int32,
        name: UnsafePointer<CChar>,
        list: inout attrlist,
        noFollowAny: Bool = false
    ) -> AttributeValues {
        var values = AttributeValues()
        withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 128) { storage in
            let result = attributeReader(
                parentDescriptor,
                name,
                &list,
                storage.baseAddress,
                storage.count,
                // No FSOPT_PACK_INVAL_ATTRS: the decoding below reads only the
                // returned attributes, so an invalid one must not keep a slot.
                UInt((noFollowAny ? FSOPT_NOFOLLOW_ANY : FSOPT_NOFOLLOW) | FSOPT_ATTR_CMN_EXTENDED)
            )
            guard result == 0 else { return }
            // Not zeroed: decoding stops at the length the reply starts with,
            // so it reads only bytes the call wrote.
            var cursor = 0
            guard let length: UInt32 = readValue(UnsafeRawBufferPointer(storage), at: &cursor) else { return }
            let buffer = UnsafeRawBufferPointer(start: storage.baseAddress, count: min(Int(length), storage.count))
            guard let returned: attribute_set_t = readValue(buffer, at: &cursor) else { return }
            if returned.commonattr & attrgroup_t(ATTR_CMN_DEVID) != 0 {
                values.deviceID = readValue(buffer, at: &cursor)
            }
            if returned.commonattr & attrgroup_t(ATTR_CMN_OBJTYPE) != 0 {
                values.objectType = readValue(buffer, at: &cursor)
            }
            if returned.commonattr & attrgroup_t(ATTR_CMN_FLAGS) != 0 {
                values.fileFlags = readValue(buffer, at: &cursor)
            }
            if returned.commonattr & attrgroup_t(ATTR_CMN_FILEID) != 0 {
                values.fileID = readValue(buffer, at: &cursor)
            }
            if returned.dirattr & attrgroup_t(ATTR_DIR_ALLOCSIZE) != 0 {
                values.allocatedBytes = readValue(buffer, at: &cursor)
            }
            if returned.fileattr & attrgroup_t(ATTR_FILE_LINKCOUNT) != 0 {
                values.linkCount = readValue(buffer, at: &cursor)
            }
            if returned.fileattr & attrgroup_t(ATTR_FILE_TOTALSIZE) != 0 {
                values.logicalBytes = readValue(buffer, at: &cursor)
            }
            if returned.fileattr & attrgroup_t(ATTR_FILE_ALLOCSIZE) != 0 {
                values.allocatedBytes = readValue(buffer, at: &cursor)
            }
            if returned.forkattr & attrgroup_t(ATTR_CMNEXT_CLONEID) != 0 {
                values.cloneID = readValue(buffer, at: &cursor)
            }
            if returned.forkattr & attrgroup_t(ATTR_CMNEXT_EXT_FLAGS) != 0 {
                let extendedFlags: UInt64? = readValue(buffer, at: &cursor)
                values.sharesAllBlocks = extendedFlags.map {
                    $0 & UInt64(EF_SHARES_ALL_BLOCKS) != 0
                } ?? false
            }
            if returned.forkattr & attrgroup_t(ATTR_CMNEXT_CLONE_REFCNT) != 0 {
                values.cloneReferenceCount = readValue(buffer, at: &cursor)
            }
        }
        return values
    }

    func cloneMappingSupported(descriptor: Int32) -> Bool {
        var list = attrlist()
        list.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        list.volattr = attrgroup_t(ATTR_VOL_INFO) | attrgroup_t(ATTR_VOL_CAPABILITIES)
        var buffer = [UInt8](repeating: 0, count: 128)
        let result = buffer.withUnsafeMutableBytes { bytes in
            getattrlistat(descriptor, ".", &list, bytes.baseAddress, bytes.count, 0)
        }
        guard result == 0 else { return false }
        var cursor = 4
        guard let capabilities: vol_capabilities_attr_t = readValue(buffer, at: &cursor) else {
            return false
        }
        return withUnsafeBytes(of: capabilities.capabilities) { supported in
            withUnsafeBytes(of: capabilities.valid) { valid in
                let supportedWords = supported.bindMemory(to: UInt32.self)
                let validWords = valid.bindMemory(to: UInt32.self)
                let mask = UInt32(VOL_CAP_FMT_CLONE_MAPPING)
                return supportedWords[Int(VOL_CAPABILITIES_FORMAT)] & mask != 0
                    && validWords[Int(VOL_CAPABILITIES_FORMAT)] & mask != 0
            }
        }
    }

    func readValue<T>(_ buffer: [UInt8], at cursor: inout Int) -> T? {
        buffer.withUnsafeBytes { bytes in readValue(bytes, at: &cursor) }
    }

    func readValue<T>(_ buffer: UnsafeRawBufferPointer, at cursor: inout Int) -> T? {
        let alignment = min(MemoryLayout<T>.alignment, MemoryLayout<UInt32>.alignment)
        cursor = (cursor + alignment - 1) & ~(alignment - 1)
        guard cursor + MemoryLayout<T>.size <= buffer.count else { return nil }
        let value: T = buffer.baseAddress!.advanced(by: cursor).loadUnaligned(as: T.self)
        cursor += MemoryLayout<T>.size
        return value
    }

    func allocatedSizeFromURL(descriptor: Int32?, kind: NodeKind) -> UInt64? {
        guard kind != .symbolicLink, let descriptor else { return nil }
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(descriptor, F_GETPATH, &path) == 0 else { return nil }
        let url = URL(fileURLWithFileSystemRepresentation: path, isDirectory: kind == .directory, relativeTo: nil)
        guard let value = try? url.resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize,
              value >= 0 else { return nil }
        return UInt64(value)
    }

    func allocatedBytes(from status: stat) -> UInt64? {
        guard status.st_blocks >= 0 else { return nil }
        let blocks = UInt64(status.st_blocks)
        let (bytes, overflow) = blocks.multipliedReportingOverflow(by: 512)
        return overflow ? nil : bytes
    }

    func reportedBytes(
        source: MacScanSource,
        kind: NodeKind,
        attributes: AttributeValues,
        status: stat,
        descriptor: Int32?
    ) -> UInt64? {
        switch source {
        case .localAllocated:
            return attributes.allocatedBytes
                ?? allocatedSizeFromURL(descriptor: descriptor, kind: kind)
                ?? allocatedBytes(from: status)
        case .fileProvider, .mountedNonLocal:
            if kind.isContainer { return 0 }
            if let logicalBytes = attributes.logicalBytes { return logicalBytes }
            guard status.st_size >= 0 else { return nil }
            return UInt64(status.st_size)
        }
    }

    func classifyRoot(_ evidence: MacRootClassificationEvidence) -> MacScanSource {
        if evidence.isFileProviderManaged { return .fileProvider }
        return evidence.volumeIsLocal ? .localAllocated : .mountedNonLocal
    }

    /// What a local volume is mounted from; nil when it isn't local or can't
    /// be read.
    func localVolumeSource(descriptor: Int32) -> String? {
        var values = statfs()
        guard fstatfs(descriptor, &values) == 0,
              values.f_flags & UInt32(MNT_LOCAL) != 0 else { return nil }
        return withUnsafePointer(to: &values.f_mntfromname) { pointer in
            pointer.withMemoryRebound(to: CChar.self, capacity: Int(MNAMELEN)) {
                String(cString: $0)
            }
        }
    }

    func resolveStorageIdentity(
        scope: VolumeScopeID,
        objectID: UInt64,
        cloneMappingSupported: Bool,
        cloneID: UInt64?,
        cloneReferenceCount: UInt32?,
        sharesAllBlocks: Bool,
        hardLinkRequired: Bool
    ) -> StorageIdentity? {
        if cloneMappingSupported,
           let cloneID,
           cloneID != 0,
           let cloneReferenceCount,
           cloneReferenceCount > 1,
           sharesAllBlocks {
            return .fullClone(StorageObjectKey(scope: scope, object: cloneID))
        }
        return hardLinkRequired
            ? .hardLink(StorageObjectKey(scope: scope, object: objectID))
            : nil
    }

    func resolvedTargetScope(
        status: stat,
        firstComponent: UnsafeRawBufferPointer,
        parent: MacDirectoryHandle
    ) -> VolumeScopeID {
        let targetIdentity = identity(from: status)
        if targetIdentity.device == parent.identity.device { return parent.scope }
        let isRootFirmlink = Self.withNullTerminatedName(firstComponent) { name in
            var firstStatus = stat()
            return fstatat(parent.rootLease.descriptor, name, &firstStatus, AT_SYMLINK_NOFOLLOW) == 0
                && (firstStatus.st_flags & UInt32(SF_FIRMLINK)) != 0
        }
        return isRootFirmlink ? parent.rootLease.scope : volumeScope(from: status)
    }

    func isPackage(
        descriptor: Int32?,
        expectedIdentity: FileIdentity? = nil
    ) -> Bool {
        guard let measurements = packageClassificationMeasurements else {
            let classification = packageClassification(
                descriptor: descriptor,
                expectedIdentity: expectedIdentity
            )
            stableIdentityOpportunity?.record(
                identity: expectedIdentity,
                result: classification.result
            )
            return classification.result
        }
        let clock = ContinuousClock()
        let startedAt = clock.now
        let classification = packageClassification(
            descriptor: descriptor,
            expectedIdentity: expectedIdentity
        )
        measurements.record(
            isPackage: classification.result,
            usedFallback: classification.usedFallback,
            duration: startedAt.duration(to: clock.now)
        )
        stableIdentityOpportunity?.record(
            identity: expectedIdentity,
            result: classification.result
        )
        return classification.result
    }

    func foundationPackageOracle(descriptor: Int32?) -> Bool {
        packageClassificationOracle(descriptor)
    }

    private func packageClassification(
        descriptor: Int32?,
        expectedIdentity: FileIdentity?
    ) -> (result: Bool, usedFallback: Bool) {
        guard packageClassificationStrategy == .automatic,
              let accelerator = packageClassificationAccelerator else {
            return (foundationPackageOracle(descriptor: descriptor), true)
        }
        guard let descriptor else {
            return (foundationPackageOracle(descriptor: nil), true)
        }
        guard let expectedIdentity else {
            return (foundationPackageOracle(descriptor: descriptor), true)
        }
        switch accelerator(descriptor, expectedIdentity) {
        case let .package(classifiedIdentity):
            return classifiedIdentity == expectedIdentity
                ? (true, false)
                : (foundationPackageOracle(descriptor: descriptor), true)
        case let .nonPackage(classifiedIdentity):
            return classifiedIdentity == expectedIdentity
                ? (false, false)
                : (foundationPackageOracle(descriptor: descriptor), true)
        case .unknown:
            return (foundationPackageOracle(descriptor: descriptor), true)
        }
    }

    /// `current` is what `fileStatus(descriptor:)` read from `descriptor`.
    func isMountedRoot(descriptor: Int32, status current: stat) -> Bool {
        var parent = stat()
        guard fstatat(descriptor, "..", &parent, 0) == 0 else { return false }
        return current.st_dev != parent.st_dev || current.st_ino == parent.st_ino
    }

    func fileStatus(descriptor: Int32) throws -> stat {
        var status = stat()
        guard fstat(descriptor, &status) == 0 else {
            throw MacAdapterError.io(operation: "inspect descriptor", code: errno)
        }
        return status
    }

    func identity(from status: stat) -> FileIdentity {
        FileIdentity(device: unsignedDeviceID(status.st_dev), object: UInt64(status.st_ino))
    }

    func volumeScope(from status: stat) -> VolumeScopeID {
        VolumeScopeID(low: unsignedDeviceID(status.st_dev))
    }

    func nodeKind(mode: mode_t) -> NodeKind {
        switch mode & S_IFMT {
        case S_IFREG: .regularFile
        case S_IFDIR: .directory
        case S_IFLNK: .symbolicLink
        default: .other
        }
    }

    func rootError(_ code: Int32) -> MacAdapterError {
        switch code {
        case EACCES, EPERM: .authorizationDenied
        case ENOENT, ENOTDIR: .rootUnavailable
        case ELOOP: .invalidRoot
        default: .io(operation: "open root", code: code)
        }
    }

    func issue(for code: Int32) -> MacEntryIssue {
        switch code {
        case EACCES, EPERM: .permissionDenied
        case ENOENT: .vanished
        case ESTALE: .replaced
        case EDEADLK: .materializationRequired
        default: .recoverableIO(code: code)
        }
    }

    /// The entry's name, read in place until the next `readdir`.
    func rawNameView(_ entry: UnsafePointer<dirent>) -> UnsafeRawBufferPointer {
        let count = Int(entry.pointee.d_namlen)
        guard count > 0, let nameOffset = MemoryLayout<dirent>.offset(of: \dirent.d_name) else {
            return UnsafeRawBufferPointer(start: nil, count: 0)
        }
        return UnsafeRawBufferPointer(start: UnsafeRawPointer(entry) + nameOffset, count: count)
    }

    func rawNameBytes(_ entry: UnsafePointer<dirent>) -> [UInt8] {
        Array(rawNameView(entry))
    }

    static func isDotName(_ name: UnsafeRawBufferPointer) -> Bool {
        (name.count == 1 || name.count == 2) && name.allSatisfy { $0 == 46 }
    }

    /// The pending entries with their names in one buffer of the folder's
    /// names, in an exactly sized array; empties both scratches.
    static func packedEntries<Entry>(
        _ names: inout PackedNameScratch,
        _ pending: inout [MacEntry],
        _ transform: (MacEntry) -> Entry
    ) -> [Entry] {
        let buffer = names.take()
        var entries: [Entry] = []
        entries.reserveCapacity(pending.count)
        for entry in pending { entries.append(transform(entry.packing(buffer))) }
        pending.removeAll(keepingCapacity: pending.count <= pooledEntryLimit)
        return entries
    }

    static func withNullTerminatedName<Name: Collection, T>(
        _ bytes: Name,
        _ body: (UnsafePointer<CChar>) -> T
    ) -> T where Name.Element == UInt8 {
        withNullTerminatedPath(CollectionOfOne(bytes), body)
    }

    /// `components` joined by "/" and ended with a NUL, built on the stack,
    /// not zeroed, for the system call `body` makes.
    static func withNullTerminatedPath<Components: Collection, T>(
        _ components: Components,
        _ body: (UnsafePointer<CChar>) -> T
    ) -> T where Components.Element: Collection, Components.Element.Element == UInt8 {
        let count = components.reduce(0) { $0 + $1.count + 1 }
        return withUnsafeTemporaryAllocation(of: UInt8.self, capacity: max(count, 1)) { buffer in
            var end = 0
            for (index, component) in components.enumerated() {
                if index > 0 {
                    buffer[end] = 47
                    end += 1
                }
                _ = UnsafeMutableBufferPointer(rebasing: buffer[end...]).initialize(fromContentsOf: component)
                end += component.count
            }
            buffer[end] = 0
            return buffer.withMemoryRebound(to: CChar.self) { body($0.baseAddress!) }
        }
    }
}
