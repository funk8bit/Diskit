import DiskitScanner
import Glibc

struct LinuxMountSource: Equatable, Sendable {
    let mountID: UInt64
    let deviceMajor: UInt64
    let deviceMinor: UInt64
    let root: String
    let mountPoint: String
    let fileSystemType: String
    let source: String

    var mediaClass: ScanMediaClass {
        if Self.isNetworkFileSystem(fileSystemType) {
            return .nonLocal
        }
        return LinuxMediaClassifier.mediaClass(for: self)
    }

    // This is intentionally an allowlist. In particular, "fuse" and unknown
    // types stay local-unknown: neither one is evidence of a remote source.
    // The desktop's FUSE views of the locations people browse (GVFS's
    // gvfsd-fuse, KDE's kio-fuse) are non-local for every backend: none
    // serves local storage through them.
    private static let knownNetworkFileSystems: Set<String> = [
        "9p", "afs", "ceph", "cifs", "coda", "davfs", "glusterfs",
        "lustre", "ncpfs", "nfs", "nfs4", "smb3",
        "fuse.ceph", "fuse.curlftpfs", "fuse.davfs", "fuse.gcsfuse",
        "fuse.glusterfs", "fuse.gvfsd-fuse", "fuse.kio-fuse", "fuse.rclone",
        "fuse.s3fs", "fuse.sshfs",
    ]

    static func isNetworkFileSystem(_ type: String) -> Bool {
        knownNetworkFileSystems.contains(type.lowercased())
    }

    static func record(mountID: UInt64, mountInfo: String) -> Self? {
        for line in mountInfo.split(separator: "\n", omittingEmptySubsequences: true) {
            let halves = line.split(separator: " - ", maxSplits: 1, omittingEmptySubsequences: false)
            guard halves.count == 2 else { continue }
            let before = halves[0].split(whereSeparator: { $0 == " " || $0 == "\t" })
            let after = halves[1].split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard before.count >= 6,
                  after.count >= 3,
                  UInt64(before[0]) == mountID,
                  let device = blockDeviceID(String(before[2])) else {
                continue
            }
            return Self(
                mountID: mountID,
                deviceMajor: device.major,
                deviceMinor: device.minor,
                root: decodeMountInfoField(before[3]),
                mountPoint: decodeMountInfoField(before[4]),
                fileSystemType: decodeMountInfoField(after[0]),
                source: decodeMountInfoField(after[1])
            )
        }
        return nil
    }

    static func readMountInfo() -> String? {
        guard let stream = fopen("/proc/self/mountinfo", "re") else { return nil }
        defer { fclose(stream) }
        var buffer: UnsafeMutablePointer<CChar>?
        var capacity = 0
        defer { free(buffer) }
        var result = ""
        while getline(&buffer, &capacity, stream) >= 0 {
            guard let buffer else { return nil }
            result += String(cString: buffer)
        }
        return result
    }

    private static func decodeMountInfoField(_ field: Substring) -> String {
        let bytes = Array(field.utf8)
        var decoded: [UInt8] = []
        decoded.reserveCapacity(bytes.count)
        var index = 0
        while index < bytes.count {
            if bytes[index] == 0x5c,
               index + 3 < bytes.count,
               let value = octal(bytes[index + 1], bytes[index + 2], bytes[index + 3]) {
                decoded.append(value)
                index += 4
            } else {
                decoded.append(bytes[index])
                index += 1
            }
        }
        return String(decoding: decoded, as: UTF8.self)
    }

    private static func octal(_ first: UInt8, _ second: UInt8, _ third: UInt8) -> UInt8? {
        guard (0x30...0x37).contains(first),
              (0x30...0x37).contains(second),
              (0x30...0x37).contains(third) else {
            return nil
        }
        return (first - 0x30) * 64 + (second - 0x30) * 8 + (third - 0x30)
    }

    private static func blockDeviceID(_ value: String) -> LinuxBlockDeviceID? {
        let fields = value.split(separator: ":", omittingEmptySubsequences: false)
        guard fields.count == 2,
              let major = UInt64(fields[0]),
              let minor = UInt64(fields[1]) else {
            return nil
        }
        return LinuxBlockDeviceID(major: major, minor: minor)
    }
}

extension LinuxMetadataAdapter {
    static func mountSource(
        metadata: LinuxFileMetadata,
        mountInfo: String? = nil
    ) -> LinuxMountSource? {
        guard metadata.mountIDAvailable else { return nil }
        guard let contents = mountInfo ?? LinuxMountSource.readMountInfo() else { return nil }
        return LinuxMountSource.record(
            mountID: metadata.identity.scope.low,
            mountInfo: contents
        )
    }
}

extension LinuxMetadataAdapter {
    /// Unknown/FUSE filesystems are not evidence of either local or remote storage.
    public static func volumeLocation(fileSystemType: String) -> String {
        let type = fileSystemType.lowercased()
        if LinuxMountSource.isNetworkFileSystem(type) { return "provider" }
        if ["ext2", "ext3", "ext4", "btrfs", "xfs", "zfs", "tmpfs", "ramfs",
            "vfat", "exfat", "ntfs", "ntfs3", "iso9660", "udf", "squashfs"].contains(type) {
            return "local"
        }
        return "unknown"
    }
}
