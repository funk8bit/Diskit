import CDiskitLinux
import DiskitScanner
import Foundation

struct LinuxBlockDeviceID: Hashable, Sendable {
    let major: UInt64
    let minor: UInt64

    init(major: UInt64, minor: UInt64) {
        self.major = major
        self.minor = minor
    }

    init?(_ value: String) {
        let fields = value.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: ":", omittingEmptySubsequences: false)
        guard fields.count == 2,
              let major = UInt64(fields[0]),
              let minor = UInt64(fields[1]) else {
            return nil
        }
        self.init(major: major, minor: minor)
    }

    var sysfsName: String { "\(major):\(minor)" }
}

enum LinuxMediaClassifier {
    private static let supportedLocalFileSystems: Set<String> = [
        "btrfs", "ext4",
    ]

    static func mediaClass(
        for mount: LinuxMountSource,
        sysfsRoot: String = "/sys",
        blockDeviceIdentity: ((String) -> LinuxBlockDeviceID?)? = nil
    ) -> ScanMediaClass {
        let fileSystem = mount.fileSystemType.lowercased()
        guard supportedLocalFileSystems.contains(fileSystem),
              mount.source.hasPrefix("/dev/") else {
            return .localUnknown
        }

        let identity = blockDeviceIdentity ?? nativeBlockDeviceIdentity
        guard let sourceDevice = identity(mount.source) else {
            return .localUnknown
        }

        let devices: Set<LinuxBlockDeviceID>
        if fileSystem == "btrfs" {
            guard let btrfsDevices = btrfsDevices(
                containing: sourceDevice,
                sysfsRoot: sysfsRoot
            ) else {
                return .localUnknown
            }
            devices = btrfsDevices
        } else {
            guard sourceDevice == LinuxBlockDeviceID(
                major: mount.deviceMajor,
                minor: mount.deviceMinor
            ) else {
                return .localUnknown
            }
            devices = [sourceDevice]
        }

        guard !devices.isEmpty else { return .localUnknown }
        for device in devices {
            guard isUnambiguouslyNonRotational(device, sysfsRoot: sysfsRoot) else {
                return .localUnknown
            }
        }
        return .localSolidState
    }

    private static func nativeBlockDeviceIdentity(_ path: String) -> LinuxBlockDeviceID? {
        var major: UInt64 = 0
        var minor: UInt64 = 0
        let result = path.withCString {
            du_linux_block_device_identity($0, &major, &minor)
        }
        guard result == 0 else { return nil }
        return LinuxBlockDeviceID(major: major, minor: minor)
    }

    private static func btrfsDevices(
        containing sourceDevice: LinuxBlockDeviceID,
        sysfsRoot: String
    ) -> Set<LinuxBlockDeviceID>? {
        let root = URL(fileURLWithPath: sysfsRoot)
            .appendingPathComponent("fs/btrfs", isDirectory: true)
        guard let fileSystems = directoryNames(at: root) else { return nil }
        var matches: [Set<LinuxBlockDeviceID>] = []
        for fileSystem in fileSystems where fileSystem != "features" {
            let devicesRoot = root
                .appendingPathComponent(fileSystem, isDirectory: true)
                .appendingPathComponent("devices", isDirectory: true)
            guard let names = directoryNames(at: devicesRoot), !names.isEmpty else {
                continue
            }
            var devices: Set<LinuxBlockDeviceID> = []
            var complete = true
            for name in names {
                let target = devicesRoot.appendingPathComponent(name)
                    .resolvingSymlinksInPath()
                guard let device = readDeviceID(
                    at: target.appendingPathComponent("dev")
                ) else {
                    complete = false
                    break
                }
                devices.insert(device)
            }
            if complete, devices.contains(sourceDevice) {
                matches.append(devices)
            }
        }
        guard matches.count == 1 else { return nil }
        return matches[0]
    }

    private static func isUnambiguouslyNonRotational(
        _ device: LinuxBlockDeviceID,
        sysfsRoot: String
    ) -> Bool {
        let link = URL(fileURLWithPath: sysfsRoot)
            .appendingPathComponent("dev/block/\(device.sysfsName)")
        let resolved = link.resolvingSymlinksInPath()
        guard readDeviceID(at: resolved.appendingPathComponent("dev")) == device,
              let target = physicalQueueTarget(for: resolved),
              directoryIsEmpty(target.appendingPathComponent("slaves")),
              readDeviceID(at: target.appendingPathComponent("dev")) != nil,
              let rotational = readTrimmed(
                at: target.appendingPathComponent("queue/rotational")
              ),
              rotational == "0" else {
            return false
        }
        return true
    }

    private static func physicalQueueTarget(for device: URL) -> URL? {
        let partition = device.appendingPathComponent("partition")
        if FileManager.default.fileExists(atPath: partition.path) {
            guard let value = readTrimmed(at: partition),
                  UInt64(value) != nil else {
                return nil
            }
            return device.deletingLastPathComponent()
        }
        return device
    }

    private static func directoryNames(at url: URL) -> [String]? {
        try? FileManager.default.contentsOfDirectory(atPath: url.path).sorted()
    }

    private static func directoryIsEmpty(_ url: URL) -> Bool {
        guard let names = directoryNames(at: url) else { return false }
        return names.isEmpty
    }

    private static func readDeviceID(at url: URL) -> LinuxBlockDeviceID? {
        guard let value = readTrimmed(at: url) else { return nil }
        return LinuxBlockDeviceID(value)
    }

    private static func readTrimmed(at url: URL) -> String? {
        try? String(contentsOf: url, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
