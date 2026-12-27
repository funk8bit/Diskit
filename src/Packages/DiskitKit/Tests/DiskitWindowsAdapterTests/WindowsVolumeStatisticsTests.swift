import Foundation
import Testing
import WinSDK
@testable import DiskitScanner
@testable import DiskitWindowsAdapter

@Suite("Windows volume statistics")
struct WindowsVolumeStatisticsTests {
    @Test(.enabled(
        if: temporaryVolumeIneligibility == nil,
        Comment(rawValue: temporaryVolumeIneligibility ?? "")
    ))
    func volumeRootSuppliesReconciliationMatchingExplorerTotals() async throws {
        let volume = try volumeRoot(of: FileManager.default.temporaryDirectory.path)
        let resolved = try await WindowsMetadataAdapter().scanRootToken(atPath: volume).consume()
        let source = try #require(resolved.reconciliation)
        var total = ULARGE_INTEGER()
        var free = ULARGE_INTEGER()
        #expect(volume.withWindowsWideString { GetDiskFreeSpaceExW($0, nil, &total, &free) })
        // A source exists only without a per-user quota, where the
        // volume-wide totals are also the caller-visible ones Explorer shows.
        #expect(source.initial.capacityBytes == total.QuadPart)
        // Free space is not compared: the volume may change between samples.
        #expect(source.initial.usedBytes <= source.initial.capacityBytes)
        #expect(source.initial.identity.count == 4)
        // The completion sample names the same volume.
        let completed = try #require(await source.completionSample())
        #expect(completed.identity == source.initial.identity)
        #expect(completed.capacityBytes == source.initial.capacityBytes)
    }

    @Test func folderRootHasNoReconciliation() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("diskit-windows-volume-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let resolved = try await WindowsMetadataAdapter().scanRootToken(atPath: folder.path).consume()
        #expect(resolved.reconciliation == nil)
    }

    @Test(.enabled(
        if: temporaryVolumeIneligibility == nil,
        Comment(rawValue: temporaryVolumeIneligibility ?? "")
    ))
    func canonicalVolumeRootAndDriveRootAgree() throws {
        let volume = try volumeRoot(of: FileManager.default.temporaryDirectory.path)
        var name = [WCHAR](repeating: 0, count: 64)
        let named = volume.withWindowsWideString { input in
            name.withUnsafeMutableBufferPointer {
                GetVolumeNameForVolumeMountPointW(input, $0.baseAddress, DWORD($0.count))
            }
        }
        try #require(named)
        let canonical = try WindowsCanonicalPath(utf16: Array(name.prefix { $0 != 0 }))
        #expect(canonical.isVolumeRoot)
        let byGUID = try #require(WindowsVolumeStatistics.reconciliationSource(root: canonical))
        let byLetter = try #require(WindowsVolumeStatistics.reconciliationSource(volumePath: volume))
        #expect(byGUID.initial.identity == byLetter.initial.identity)
        #expect(byGUID.initial.capacityBytes == byLetter.initial.capacityBytes)
        let below = try WindowsCanonicalPath(utf16: Array(name.prefix { $0 != 0 }) + Array("Users".utf16))
        #expect(WindowsVolumeStatistics.reconciliationSource(root: below) == nil)
    }

    /// A per-user quota or block refcounting legitimately leaves a volume
    /// without a source, so the volume tests here need neither.
    @Test func quotaAndBlockRefcountingSamplesHaveNoStatistics() throws {
        var space = DISK_SPACE_INFORMATION()
        space.ActualTotalAllocationUnits = 1_000
        space.ActualAvailableAllocationUnits = 400
        space.CallerTotalAllocationUnits = 1_000
        space.CallerAvailableAllocationUnits = 400
        space.SectorsPerAllocationUnit = 8
        space.BytesPerSector = 512
        let plain = try #require(WindowsVolumeStatistics.statistics(serial: 0x0102_0304, flags: 0, space: space))
        #expect(plain.identity == [0x04, 0x03, 0x02, 0x01])
        #expect(plain.capacityBytes == 1_000 * 4_096)
        #expect(plain.usedBytes == 600 * 4_096)

        let refcounting = DWORD(FILE_SUPPORTS_BLOCK_REFCOUNTING)
        #expect(WindowsVolumeStatistics.statistics(serial: 1, flags: refcounting, space: space) == nil)
        var quota = space
        quota.CallerTotalAllocationUnits = 500
        quota.CallerAvailableAllocationUnits = 100
        #expect(WindowsVolumeStatistics.statistics(serial: 1, flags: 0, space: quota) == nil)
        var limitedFree = space
        limitedFree.CallerAvailableAllocationUnits = 100
        #expect(WindowsVolumeStatistics.statistics(serial: 1, flags: 0, space: limitedFree) == nil)
    }

    private func volumeRoot(of path: String) throws -> String {
        try #require(Self.volumePath(of: path))
    }

    private static func volumePath(of path: String) -> String? {
        var buffer = [WCHAR](repeating: 0, count: 512)
        let ok = path.withWindowsWideString { input in
            buffer.withUnsafeMutableBufferPointer {
                GetVolumePathNameW(input, $0.baseAddress, DWORD($0.count))
            }
        }
        guard ok else { return nil }
        return String(decoding: buffer.prefix { $0 != 0 }, as: UTF16.self)
    }

    /// Why the temporary folder's volume cannot supply a reconciliation
    /// source, or nil when it can: it must be an accepted root filesystem
    /// with equal caller and actual totals and no block refcounting. Read
    /// only; host quotas are never changed.
    private static let temporaryVolumeIneligibility: String? = {
        let prefix = "the temporary folder's volume cannot supply a reconciliation source"
        guard let volume = volumePath(of: FileManager.default.temporaryDirectory.path) else {
            return "\(prefix): GetVolumePathNameW failed (error \(GetLastError()))"
        }
        var fileSystem = [WCHAR](repeating: 0, count: 64)
        var flags: DWORD = 0
        let named = volume.withWindowsWideString { path in
            fileSystem.withUnsafeMutableBufferPointer {
                GetVolumeInformationW(path, nil, 0, nil, nil, &flags, $0.baseAddress, DWORD($0.count))
            }
        }
        guard named else {
            return "\(prefix): GetVolumeInformationW failed for \(volume) (error \(GetLastError()))"
        }
        let name = String(decoding: fileSystem.prefix { $0 != 0 }, as: UTF16.self)
        let driveType = volume.withWindowsWideString { GetDriveTypeW($0) }
        guard WindowsVolumeCapability.fileSystemKind(name: name, driveType: driveType) != nil else {
            return "\(prefix): \(volume) is \(name), drive type \(driveType), not an accepted root"
        }
        guard flags & DWORD(FILE_SUPPORTS_BLOCK_REFCOUNTING) == 0 else {
            return "\(prefix): \(volume) refcounts blocks"
        }
        var space = DISK_SPACE_INFORMATION()
        let queried = volume.withWindowsWideString { GetDiskSpaceInformationW($0, &space) }
        guard queried >= 0 else {
            return "\(prefix): GetDiskSpaceInformationW failed for \(volume) (HRESULT \(queried))"
        }
        guard space.CallerTotalAllocationUnits == space.ActualTotalAllocationUnits,
              space.CallerAvailableAllocationUnits == space.ActualAvailableAllocationUnits else {
            return "\(prefix): \(volume) has a per-user quota (caller and actual totals differ)"
        }
        return nil
    }()
}
