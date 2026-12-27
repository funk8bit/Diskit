/// Shared Linux overview policy. The native adapter supplies mount metadata;
/// this rule never manufactures scan or mutation capabilities.
public enum LinuxMountVisibility {
    public static func includes(path: String, systemInternal: Bool) -> Bool {
        guard path.hasPrefix("/"), !path.hasPrefix("/run/user/") else { return false }
        // Root and a separately mounted /home remain ordinary entry points,
        // including Btrfs installations whose /home is classified internal.
        return path == "/" || path == "/home" || !systemInternal
    }
}
