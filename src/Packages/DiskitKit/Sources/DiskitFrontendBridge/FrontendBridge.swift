import DiskitFrontendCore
import DiskitProductCore
import DiskitScanner
import Foundation
#if os(Linux)
import DiskitLinuxAdapter
#endif

public typealias SnapshotCallback = DiskitFrontendCore.SnapshotCallback

/// A filesystem path received as bytes. Linux frontends pass raw bytes, and
/// `String(cString:)` would repair invalid UTF-8 with U+FFFD, naming a different
/// file. A path that doesn't round-trip keeps that repaired copy for display
/// only; the session refuses to act on it.
struct BridgePath {
    let path: String
    let isRepresentable: Bool

    init(_ bytes: UnsafePointer<CChar>) {
        if let exact = String(validatingCString: bytes) {
            path = exact; isRepresentable = true
        } else {
            path = String(cString: bytes); isRepresentable = false
        }
    }
}

@_cdecl("du_frontend_create")
public func duFrontendCreate(
    _ callback: @escaping SnapshotCallback,
    _ context: UnsafeMutableRawPointer?
) -> UnsafeMutableRawPointer {
    return Unmanaged.passRetained(FrontendSession(environment: .native(), callback: callback, context: context,
                                                  service: ScanService())).toOpaque()
}

@_cdecl("du_frontend_gather_running")
public func duFrontendGatherRunning(_ opaque: UnsafeMutableRawPointer?) -> Bool {
    guard let opaque else { return false }
    return Unmanaged<FrontendSession>.fromOpaque(opaque).takeUnretainedValue().gatheredOperationRunning()
}

@_cdecl("du_frontend_create_replacing")
public func duFrontendCreateReplacing(
    _ previous: UnsafeMutableRawPointer?,
    _ callback: @escaping SnapshotCallback,
    _ context: UnsafeMutableRawPointer?
) -> UnsafeMutableRawPointer {
    guard let previous else { return duFrontendCreate(callback, context) }
    let session = Unmanaged<FrontendSession>.fromOpaque(previous).takeRetainedValue()
    return Unmanaged.passRetained(session.replacement(callback: callback, context: context, service: ScanService())).toOpaque()
}

@_cdecl("du_frontend_destroy")
public func duFrontendDestroy(_ opaque: UnsafeMutableRawPointer?) {
    guard let opaque else { return }
    let session = Unmanaged<FrontendSession>.fromOpaque(opaque).takeRetainedValue()
    session.shutdown()
}

@_cdecl("du_frontend_start")
public func duFrontendStart(
    _ opaque: UnsafeMutableRawPointer?,
    _ path: UnsafePointer<CChar>?,
    _ followLinks: Bool,
    _ crossVolumes: Bool
) {
    guard let opaque, let path else { return }
    let decoded = BridgePath(path)
    Unmanaged<FrontendSession>.fromOpaque(opaque).takeUnretainedValue().start(
        path: decoded.path,
        followLinks: followLinks,
        crossVolumes: crossVolumes,
        pathIsRepresentable: decoded.isRepresentable
    )
}

#if os(Windows)
/// An MFT root received as NUL-terminated UTF-16. The MFT route opens these
/// units, so a name with an unpaired surrogate, which `String` would repair
/// to U+FFFD, still names its own folder; `path` is the display copy.
struct BridgeUTF16Path {
    let units: [UInt16]
    let path: String

    init(_ pointer: UnsafePointer<UInt16>) {
        var count = 0
        while pointer[count] != 0 { count += 1 }
        units = Array(UnsafeBufferPointer(start: pointer, count: count))
        path = String(decoding: units, as: UTF16.self)
    }
}

@_cdecl("du_frontend_start_mft")
public func duFrontendStartMFT(
    _ opaque: UnsafeMutableRawPointer?,
    _ path: UnsafePointer<UInt16>?
) {
    guard let opaque, let path else { return }
    let decoded = BridgeUTF16Path(path)
    Unmanaged<FrontendSession>.fromOpaque(opaque).takeUnretainedValue().start(
        path: decoded.path,
        followLinks: false,
        crossVolumes: false,
        useMFT: true,
        mftPathUTF16: decoded.units
    )
}

@_cdecl("du_frontend_start_mft_with_options")
public func duFrontendStartMFTWithOptions(
    _ opaque: UnsafeMutableRawPointer?,
    _ path: UnsafePointer<UInt16>?,
    _ maximumReadSize: UInt32,
    _ reuseReadBuffer: Bool,
    _ avoidCommonAttributeCopy: Bool,
    _ useContiguousDisplayNameDecoding: Bool,
    _ collectTreeStoreAttribution: Bool,
    _ useSingleProbeNameInterning: Bool,
    _ collectEdgeAttribution: Bool
) {
    guard let opaque, let path else { return }
    let decoded = BridgeUTF16Path(path)
    Unmanaged<FrontendSession>.fromOpaque(opaque).takeUnretainedValue().start(
        path: decoded.path,
        followLinks: false,
        crossVolumes: false,
        useMFT: true,
        maximumMFTReadSize: Int(maximumReadSize),
        reuseMFTReadBuffer: reuseReadBuffer,
        avoidCommonMFTAttributeCopy: avoidCommonAttributeCopy,
        useContiguousMFTDisplayNameDecoding:
            useContiguousDisplayNameDecoding,
        collectMFTTreeStoreAttribution:
            collectTreeStoreAttribution,
        useSingleProbeNameInterning:
            useSingleProbeNameInterning,
        collectMFTEdgeAttribution: collectEdgeAttribution,
        mftPathUTF16: decoded.units
    )
}

#endif

@_cdecl("du_frontend_rescan_folder")
public func duFrontendRescanFolder(
    _ opaque: UnsafeMutableRawPointer?,
    _ followLinks: Bool,
    _ crossVolumes: Bool
) -> Bool {
    guard let opaque else { return false }
    return Unmanaged<FrontendSession>.fromOpaque(opaque).takeUnretainedValue()
        .rescanOpenFolder(followLinks: followLinks, crossVolumes: crossVolumes)
}

@_cdecl("du_frontend_cancel")
public func duFrontendCancel(_ opaque: UnsafeMutableRawPointer?) {
    guard let opaque else { return }
    Unmanaged<FrontendSession>.fromOpaque(opaque).takeUnretainedValue().cancel()
}

@_cdecl("du_frontend_snapshot_presented")
public func duFrontendSnapshotPresented(_ opaque: UnsafeMutableRawPointer?) {
    guard let opaque else { return }
    Unmanaged<FrontendSession>.fromOpaque(opaque).takeUnretainedValue()
        .snapshotDidBecomeVisible()
}

@_cdecl("du_frontend_select")
public func duFrontendSelect(
    _ opaque: UnsafeMutableRawPointer?,
    _ node: UInt32,
    _ activate: Bool
) {
    guard let opaque else { return }
    Unmanaged<FrontendSession>.fromOpaque(opaque).takeUnretainedValue().select(
        node,
        activate: activate
    )
}

@_cdecl("du_frontend_clear_selection")
public func duFrontendClearSelection(_ opaque: UnsafeMutableRawPointer?) {
    guard let opaque else { return }
    Unmanaged<FrontendSession>.fromOpaque(opaque).takeUnretainedValue()
        .clearSelection()
}

@_cdecl("du_frontend_navigate")
public func duFrontendNavigate(_ opaque: UnsafeMutableRawPointer?, _ node: UInt32) {
    guard let opaque else { return }
    Unmanaged<FrontendSession>.fromOpaque(opaque).takeUnretainedValue().navigate(node)
}

@_cdecl("du_frontend_back")
public func duFrontendBack(_ opaque: UnsafeMutableRawPointer?) {
    guard let opaque else { return }
    Unmanaged<FrontendSession>.fromOpaque(opaque).takeUnretainedValue().goBack()
}

@_cdecl("du_frontend_forward")
public func duFrontendForward(_ opaque: UnsafeMutableRawPointer?) {
    guard let opaque else { return }
    Unmanaged<FrontendSession>.fromOpaque(opaque).takeUnretainedValue().goForward()
}

@_cdecl("du_frontend_parent")
public func duFrontendParent(_ opaque: UnsafeMutableRawPointer?) {
    guard let opaque else { return }
    Unmanaged<FrontendSession>.fromOpaque(opaque).takeUnretainedValue().goToParent()
}

@_cdecl("du_frontend_sort")
public func duFrontendSort(_ opaque: UnsafeMutableRawPointer?, _ ascending: Bool) {
    guard let opaque else { return }
    Unmanaged<FrontendSession>.fromOpaque(opaque).takeUnretainedValue().setSortAscending(ascending)
}

@_cdecl("du_frontend_file_type_mode")
public func duFrontendFileTypeMode(
    _ opaque: UnsafeMutableRawPointer?,
    _ enabled: Bool
) {
    guard let opaque else { return }
    Unmanaged<FrontendSession>.fromOpaque(opaque)
        .takeUnretainedValue()
        .setFileTypeMode(enabled)
}

@_cdecl("du_frontend_validate_inspection")
public func duFrontendValidateInspection(
    _ opaque: UnsafeMutableRawPointer?,
    _ node: UInt32
) {
    guard let opaque else { return }
    Unmanaged<FrontendSession>.fromOpaque(opaque)
        .takeUnretainedValue()
        .validateInspection(node)
}

@_cdecl("du_frontend_gather_mode")
public func du_frontend_gather_mode(_ opaque: UnsafeMutableRawPointer?, _ enabled: Bool) {
    guard let opaque else { return }
    Unmanaged<FrontendSession>.fromOpaque(opaque).takeUnretainedValue().gatherMode(enabled)
}
@_cdecl("du_frontend_gather_toggle")
public func du_frontend_gather_toggle(_ opaque: UnsafeMutableRawPointer?, _ node: UInt32) {
    guard let opaque else { return }
    Unmanaged<FrontendSession>.fromOpaque(opaque).takeUnretainedValue().toggleGathered(node)
}
// Native delayed clicks already selected their target when the input arrived.
@_cdecl("du_frontend_gather_toggle_preserving_selection")
public func du_frontend_gather_toggle_preserving_selection(_ opaque: UnsafeMutableRawPointer?, _ node: UInt32) {
    guard let opaque else { return }
    Unmanaged<FrontendSession>.fromOpaque(opaque).takeUnretainedValue()
        .toggleGathered(node, selectingTarget: false)
}
@_cdecl("du_frontend_gather_remove")
public func du_frontend_gather_remove(_ opaque: UnsafeMutableRawPointer?, _ node: UInt32) {
    guard let opaque else { return }
    Unmanaged<FrontendSession>.fromOpaque(opaque).takeUnretainedValue().removeGathered(node)
}
@_cdecl("du_frontend_gather_clear")
public func du_frontend_gather_clear(_ opaque: UnsafeMutableRawPointer?) {
    guard let opaque else { return }
    Unmanaged<FrontendSession>.fromOpaque(opaque).takeUnretainedValue().clearGathered()
}
@_cdecl("du_frontend_gather_run")
public func du_frontend_gather_run(_ opaque: UnsafeMutableRawPointer?, _ action: UnsafePointer<CChar>?,
                                   _ destination: UnsafePointer<CChar>?) {
    guard let opaque, let action else { return }
    let decoded = destination.map(BridgePath.init)
    Unmanaged<FrontendSession>.fromOpaque(opaque).takeUnretainedValue().runGathered(
        action: String(cString: action), destination: decoded?.path,
        destinationIsRepresentable: decoded?.isRepresentable ?? true)
}
@_cdecl("du_frontend_gather_cancel")
public func du_frontend_gather_cancel(_ opaque: UnsafeMutableRawPointer?) {
    guard let opaque else { return }
    Unmanaged<FrontendSession>.fromOpaque(opaque).takeUnretainedValue().cancelGatheredOperation()
}
@_cdecl("du_frontend_gather_decide")
public func du_frontend_gather_decide(_ opaque: UnsafeMutableRawPointer?, _ prompt: UInt64,
                                     _ choice: UnsafePointer<CChar>?, _ applyAll: Bool) {
    guard let opaque, let choice else { return }
    Unmanaged<FrontendSession>.fromOpaque(opaque).takeUnretainedValue().decideGathered(
        prompt, choice: String(cString: choice), applyAll: applyAll)
}

@_cdecl("du_frontend_mount_visible")
public func duFrontendMountVisible(_ path: UnsafePointer<CChar>?, _ systemInternal: Bool) -> Bool {
    guard let path else { return false }
    return LinuxMountVisibility.includes(path: String(cString: path), systemInternal: systemInternal)
}

@_cdecl("du_frontend_inspect")
public func duFrontendInspect(_ pointer: UnsafeMutableRawPointer?, _ node: UInt32, _ request: UInt64,
                              _ callback: @escaping SnapshotCallback, _ context: UnsafeMutableRawPointer?) {
    guard let pointer else { return }
    Unmanaged<FrontendSession>.fromOpaque(pointer).takeUnretainedValue()
        .inspect(node, request: request, callback: callback, context: context)
}

@_cdecl("du_frontend_treemap_emphasis")
public func duFrontendTreemapEmphasis(_ pointer: UnsafeMutableRawPointer?, _ type: UnsafePointer<CChar>?,
                                      _ generation: UInt64) -> Bool {
    guard let pointer else { return false }
    return Unmanaged<FrontendSession>.fromOpaque(pointer).takeUnretainedValue()
        .emphasizeFileType(type.map { String(cString: $0) }, generation: generation)
}

@_cdecl("du_frontend_file_type_group")
public func duFrontendFileTypeGroup(_ pointer: UnsafeMutableRawPointer?, _ type: UnsafePointer<CChar>?, _ page: Int32) {
    guard let pointer else { return }
    Unmanaged<FrontendSession>.fromOpaque(pointer).takeUnretainedValue()
        .showFileTypeGroup(type.map { String(cString: $0) } ?? "", page: Int(page))
}

@_cdecl("du_frontend_aggregate_page")
public func duFrontendAggregatePage(_ pointer: UnsafeMutableRawPointer?, _ id: UInt32, _ page: Int32) {
    guard let pointer else { return }
    Unmanaged<FrontendSession>.fromOpaque(pointer).takeUnretainedValue().showAggregatePage(id, page: Int(page))
}

/// Stateless adapter for native item controls, including graph-only members.
@_cdecl("du_frontend_item_actions")
public func duFrontendItemActions(_ node: UInt32, _ kind: UnsafePointer<CChar>?,
                                  _ synthetic: Bool, _ gathering: Bool) -> UInt32 {
    let actions = ItemActionEligibility(node: NodeID(rawValue: node), kind: itemKind(kind),
                                        synthetic: synthetic, gathering: gathering)
    return (actions.inspect ? 1 : 0) | (actions.gather ? 2 : 0)
}

@_cdecl("du_frontend_item_actions_with_coverage")
public func duFrontendItemActionsWithCoverage(_ node: UInt32, _ kind: UnsafePointer<CChar>?,
    _ synthetic: Bool, _ gathering: Bool, _ direct: Bool, _ covered: Bool) -> UInt32 {
    ItemActionEligibility(node: NodeID(rawValue: node), kind: itemKind(kind), synthetic: synthetic,
        gathering: gathering, directlyGathered: direct, covered: covered).flags
}

/// Bounded retained lookup for the selected workspace item; no filesystem access.
@_cdecl("du_frontend_tree_item_actions")
public func duFrontendTreeItemActions(_ pointer: UnsafeMutableRawPointer?, _ node: UInt32,
    _ generation: UInt64, _ request: UInt64, _ callback: SnapshotCallback?, _ context: UnsafeMutableRawPointer?) -> Bool {
    guard let pointer, let callback else { return false }
    return Unmanaged<FrontendSession>.fromOpaque(pointer).takeUnretainedValue()
        .treeItemActions(node: node, generation: generation, request: request, callback: callback, context: context)
}

/// Read-only details for a hovered or keyboard-focused retained item.
@_cdecl("du_frontend_tree_item_details")
public func duFrontendTreeItemDetails(_ pointer: UnsafeMutableRawPointer?, _ node: UInt32,
    _ generation: UInt64, _ request: UInt64, _ callback: SnapshotCallback?, _ context: UnsafeMutableRawPointer?) -> Bool {
    guard let pointer, let callback else { return false }
    return Unmanaged<FrontendSession>.fromOpaque(pointer).takeUnretainedValue()
        .treeItemDetails(node: node, generation: generation, request: request, callback: callback, context: context)
}

/// Stateless navigation eligibility for retained native presentation metadata.
@_cdecl("du_frontend_can_open_view")
public func duFrontendCanOpenView(_ node: UInt32, _ parent: UInt32, _ hasParent: Bool,
                                  _ kind: UnsafePointer<CChar>?, _ focus: UInt32, _ synthetic: Bool) -> Bool {
    NavigationState.canOpenView(node: NodeID(rawValue: node),
        parent: hasParent ? NodeID(rawValue: parent) : nil, kind: itemKind(kind),
        focus: NodeID(rawValue: focus), synthetic: synthetic)
}

private func itemKind(_ kind: UnsafePointer<CChar>?) -> NodeKind? {
    FrontendItemCommands.kind(kind.map { String(cString: $0) })
}

@_cdecl("du_frontend_memory_pressure")
public func duFrontendMemoryPressure(_ opaque: UnsafeMutableRawPointer?, _ critical: Bool) {
    guard let opaque else { return }
    Unmanaged<FrontendSession>.fromOpaque(opaque).takeUnretainedValue()
        .memoryPressure(critical: critical)
}

// One encoder for every volume overview reply, used only under its lock, since
// any thread may ask for one. Never configured.
private let volumeOverviewEncoder = JSONEncoder()
private let volumeOverviewEncoderLock = NSLock()

// Synchronous value projection; no session mutation or filesystem access.
@_cdecl("du_frontend_volume_overview")
public func duFrontendVolumeOverview(_ total: Int64, _ free: Int64, _ available: Int64,
    _ fileSystemType: UnsafePointer<CChar>?, _ callback: SnapshotCallback,
    _ context: UnsafeMutableRawPointer?) {
    struct Overview: Encodable {
        let capacity: VolumeOverviewCapacity
        let location: String
    }
    let capacity = VolumeOverviewCapacity(capacity: total >= 0 ? UInt64(total) : nil,
        free: free >= 0 ? UInt64(free) : nil, available: available >= 0 ? UInt64(available) : nil)
    let type = fileSystemType.map { String(cString: $0) } ?? ""
#if os(Linux)
    let location = LinuxMetadataAdapter.volumeLocation(fileSystemType: type)
#else
    let location = "unknown"
    _ = type
#endif
    let overview = Overview(capacity: capacity, location: location)
    guard let data = volumeOverviewEncoderLock.withLock({ try? volumeOverviewEncoder.encode(overview) }) else { return }
    data.withUnsafeBytes { bytes in
        callback(context, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count)
    }
}

/// Additive Treemap API; the existing Sunburst ABI and snapshot fields are unchanged.
@_cdecl("du_frontend_tree_workspace")
public func duFrontendTreeWorkspace(_ opaque: UnsafeMutableRawPointer?, _ enabled: Bool) {
    guard let opaque else { return }
    Unmanaged<FrontendSession>.fromOpaque(opaque).takeUnretainedValue().setTreeWorkspaceEnabled(enabled)
}

@_cdecl("du_frontend_tree_command")
public func duFrontendTreeCommand(_ opaque: UnsafeMutableRawPointer?, _ command: Int32,
                                  _ node: UInt32, _ ascending: Bool, _ generation: UInt64) -> Bool {
    guard let opaque else { return false }
    return Unmanaged<FrontendSession>.fromOpaque(opaque).takeUnretainedValue()
        .treeCommand(command, node: node, ascending: ascending, generation: generation)
}

@_cdecl("du_frontend_tree_query")
public func duFrontendTreeQuery(_ opaque: UnsafeMutableRawPointer?, _ node: UInt32,
    _ next: Bool, _ reveal: Bool, _ generation: UInt64, _ request: UInt64,
    _ completion: @escaping SnapshotCallback, _ context: UnsafeMutableRawPointer?) -> Bool {
    guard let opaque else { return false }
    return Unmanaged<FrontendSession>.fromOpaque(opaque).takeUnretainedValue()
        .treeQuery(node: node, next: next, reveal: reveal, generation: generation, request: request,
                   callback: completion, context: context)
}

/// Automatic row materialization cannot override a newer shared collapse even
/// when the native view has not received the collapse snapshot yet.
@_cdecl("du_frontend_tree_reveal_selection")
public func duFrontendTreeRevealSelection(_ opaque: UnsafeMutableRawPointer?,
    _ generation: UInt64, _ request: UInt64, _ completion: @escaping SnapshotCallback,
    _ context: UnsafeMutableRawPointer?) -> Bool {
    guard let opaque else { return false }
    return Unmanaged<FrontendSession>.fromOpaque(opaque).takeUnretainedValue()
        .treeQuery(node: 0, next: false, reveal: true, generation: generation, request: request,
                   callback: completion, context: context, automatically: true)
}
