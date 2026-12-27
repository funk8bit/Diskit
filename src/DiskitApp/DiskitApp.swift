import AppKit
import Darwin
import DiskitLocalization
import DiskitProductCore
import DiskitMacAdapter
import DiskitScanner
import Dispatch
import QuickLookUI
import SwiftUI
import os

@main
struct DiskitApp: App {
    @StateObject private var model = ScanViewModel()
    /// The key window's chart choice, for Cmd-1 and Cmd-2 (D10 decision).
    @FocusedBinding(\.visualization) private var visualization: VisualizationKind?
    /// The key window's keyboard focus, for Open Selection and Quick Look.
    @FocusedObject private var keyFocus: WindowKeyFocus?

    init() {
        PointerEventDiagnostics.shared.installIfRequested()
    }

    var body: some Scene {
        WindowGroup {
            RootView(model: model)
        }
        // The window's minimum is its content's own minimum, and it opens at
        // its content's ideal size, which AppKit keeps on the screen (M12).
        .windowResizability(.contentMinSize)
        .windowToolbarStyle(.unified)
        .commands {
            CommandGroup(after: .sidebar) {
                // Window-wide chart keys, with Cmd for Ctrl (D10 decision, M1).
                Button(ProductText.render(ProductMessage(.chart_sunburst))) { visualization = .sunburst }
                    .keyboardShortcut("1", modifiers: .command)
                    .disabled(visualization == nil)
                Button(ProductText.render(ProductMessage(.chart_treemap))) { visualization = .treemap }
                    .keyboardShortcut("2", modifiers: .command)
                    .disabled(visualization == nil)
                Divider()
                Button(ProductText.render(ProductMessage(.navigation_back))) { model.goBack() }
                    .keyboardShortcut("[", modifiers: .command)
                    .disabled(!model.canGoBack)
                Button(ProductText.render(ProductMessage(.navigation_forward))) { model.goForward() }
                    .keyboardShortcut("]", modifiers: .command)
                    .disabled(!model.canGoForward)
                Button(ProductText.render(ProductMessage(.navigation_macos_parent))) { model.goToParent() }
                    .keyboardShortcut(.upArrow, modifiers: .command)
                    .disabled(!model.canGoToParent)
            }
            CommandGroup(after: .newItem) {
                // One search for the selection per body, not one per entry.
                let canInspect = model.canInspectSelection
                // Cmd-R rescans and Escape cancels a running scan from any
                // focused control; a shown details popup takes Escape first
                // (D10 decision, M1).
                Button(ProductText.render(ProductMessage(.rescan_label))) { model.rescan() }
                    .keyboardShortcut("r", modifiers: .command)
                    .disabled(!model.canRescan)
                Button(ProductText.render(ProductMessage(.cancel_label))) { model.cancel() }
                    .keyboardShortcut(.escape, modifiers: [])
                    .disabled(!model.canCancel)
                Button(ProductText.render(ProductMessage(.open_label))) { model.openSelection() }
                    .keyboardShortcut("o", modifiers: .command)
                    .disabled(!canInspect)
                // A focused Gathered list keeps its own current row, so Return
                // and Space do nothing there, not act on the shared selection.
                Button(ProductText.render(ProductMessage(.navigation_open_selection))) { model.activateSelection(focus: keyFocus) }
                    .keyboardShortcut(.return, modifiers: [])
                    .disabled(!model.canActivateSelection(focus: keyFocus) || keyFocus?.gatheredListFocused == true)
                // A focused File Types list has no item to Quick Look, so its
                // Space acts as a click there (D15 decision).
                Button(ProductText.render(ProductMessage(.inspection_quick_look))) { model.quickLookSelection() }
                    .keyboardShortcut(.space, modifiers: [])
                    .disabled(!canInspect || keyFocus?.fileTypeListFocused == true || keyFocus?.gatheredListFocused == true
                              || keyFocus?.focusedReturnButton != nil)
                Button(ProductText.render(ProductMessage(.inspection_reveal_in_finder))) { model.revealSelection() }
                    .keyboardShortcut("r", modifiers: [.command, .option])
                    .disabled(!canInspect)
                Divider()
                Button(model.gatherModeEnabled ? ProductText.render(ProductMessage(.gathered_stop_mode))
                       : ProductText.render(ProductMessage(.gathered_mode))) {
                    model.gatherModeEnabled.toggle()
                }
                .keyboardShortcut("g", modifiers: [.command, .shift])
                .disabled(!model.canToggleGatherMode)
            }
        }
    }
}

// strings-check: not presented (the pointer-event log and its problems go to files and the unified log)
final class PointerEventDiagnostics: @unchecked Sendable {
    static let shared = PointerEventDiagnostics()

    private let lock = NSLock()
    private var fileHandle: FileHandle?
    private var logPath = ""
    private var captureFailed = false
    private var eventMonitor: Any?

    /// Reports the problems of a requested log, independently of the log itself.
    private func report(_ message: String) {
        Logger(subsystem: "io.github.funk8bit.Diskit", category: "pointer-diagnostics")
            .error("\(message, privacy: .public)")
    }

    func installIfRequested(
        arguments: [String] = ProcessInfo.processInfo.arguments
    ) {
        guard fileHandle == nil,
              let path = Self.requestedLogPath(arguments: arguments) else { return }
        let handle: FileHandle
        do {
            handle = try Self.openPrivateLog(atPath: path)
        } catch {
            report("pointer-event log not opened path=\(path.debugDescription) error=\(error)")
            return
        }
        fileHandle = handle
        logPath = path
        let build = Bundle.main.object(
            forInfoDictionaryKey: "CFBundleVersion"
        ) as? String ?? "unknown"
        let executable = Bundle.main.executableURL?.path ?? "unknown"
        log(
            "diagnostics installed"
                + " path=\(path)"
                + " build=\(build)"
                + " pid=\(ProcessInfo.processInfo.processIdentifier)"
                + " bundle=\(Bundle.main.bundlePath.debugDescription)"
                + " executable=\(executable.debugDescription)"
        )
        eventMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [
                .leftMouseDown,
                .leftMouseUp,
                .rightMouseDown,
                .rightMouseUp,
                .otherMouseDown,
                .otherMouseUp,
            ]
        ) { [weak self] event in
            self?.log(
                "application event type=\(event.type.pointerDiagnosticName)"
                    + " clickCount=\(event.clickCount)"
                    + " timestamp=\(event.timestamp)"
                    + " window=\(event.windowNumber)"
                    + " location=\(event.locationInWindow.pointerDiagnosticText)"
                    + " modifiers=\(event.modifierFlags.rawValue)"
            )
            return event
        }
    }

    /// Diagnostics are opt-in in every configuration: without a non-empty
    /// `--pointer-log=<path>` argument nothing is installed or written.
    static func requestedLogPath(arguments: [String]) -> String? {
        let prefix = "--pointer-log="
        guard let argument = arguments.first(where: { $0.hasPrefix(prefix) }) else { return nil }
        let path = String(argument.dropFirst(prefix.count))
        return path.isEmpty ? nil : path
    }

    enum OpenFailure: Error, CustomStringConvertible {
        case system(String, Int32)
        case refused(String)

        var description: String {
            switch self {
            case let .system(operation, code):
                "\(operation) failed: \(String(cString: strerror(code))) (errno \(code))"
            case let .refused(reason): "refused: \(reason)"
            }
        }
    }

    /// Creates the log owner-only without following a final symbolic link. An
    /// existing path is reused only when it is a regular file this user owns with
    /// a single link, so a planted link or another user's file is never truncated.
    /// Throws the OS error or the refusal reason.
    static func openPrivateLog(atPath path: String) throws -> FileHandle {
        let ownerOnly = S_IRUSR | S_IWUSR
        var descriptor = Darwin.open(
            path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, ownerOnly
        )
        if descriptor < 0 {
            let code = errno
            guard code == EEXIST else { throw OpenFailure.system("create", code) }
            descriptor = Darwin.open(path, O_WRONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard descriptor >= 0 else {
                let code = errno
                throw code == ELOOP
                    ? OpenFailure.refused("the path is a symbolic link")
                    : OpenFailure.system("open existing", code)
            }
            var status = stat()
            let failure: OpenFailure? =
                if fstat(descriptor, &status) != 0 { .system("fstat", errno) }
                else if status.st_mode & S_IFMT != S_IFREG { .refused("not a regular file") }
                else if status.st_uid != getuid() { .refused("owned by another user (uid \(status.st_uid))") }
                else if status.st_nlink != 1 { .refused("\(status.st_nlink) hard links") }
                else if fchmod(descriptor, ownerOnly) != 0 { .system("fchmod", errno) }
                else if ftruncate(descriptor, 0) != 0 { .system("ftruncate", errno) }
                else { nil }
            if let failure {
                Darwin.close(descriptor)
                throw failure
            }
        }
        return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    }

    func log(_ message: @autoclosure () -> String) {
        lock.lock()
        defer { lock.unlock() }
        guard let fileHandle, !captureFailed else { return }
        let uptime = ProcessInfo.processInfo.systemUptime
        let line = String(format: "%.6f %@\n", uptime, message())
        if let data = line.data(using: .utf8) {
            do {
                try fileHandle.write(contentsOf: data)
                try fileHandle.synchronize()
            } catch {
                captureFailed = true
                report(
                    "pointer-event log write failed, capture stopped"
                        + " path=\(logPath.debugDescription) error=\(error)"
                )
            }
        }
    }
}

private extension NSEvent.EventType {
    var pointerDiagnosticName: String {
        switch self {
        case .leftMouseDown: "leftMouseDown"
        case .leftMouseUp: "leftMouseUp"
        case .rightMouseDown: "rightMouseDown"
        case .rightMouseUp: "rightMouseUp"
        case .otherMouseDown: "otherMouseDown"
        case .otherMouseUp: "otherMouseUp"
        default: "event-\(rawValue)"
        }
    }
}

extension NSEvent {
    /// AppKit numbers the mouse Back and Forward buttons, buttons 4 and 5,
    /// 3 and 4.
    static let mouseBackButton = 3
    static let mouseForwardButton = 4

    var isMouseHistoryButton: Bool {
        type == .otherMouseDown
            && (buttonNumber == NSEvent.mouseBackButton || buttonNumber == NSEvent.mouseForwardButton)
    }
}

private extension CGPoint {
    var pointerDiagnosticText: String {
        String(format: "(%.2f,%.2f)", x, y)
    }
}

private extension CGRect {
    var pointerDiagnosticText: String {
        String(
            format: "(%.2f,%.2f,%.2f,%.2f)",
            origin.x,
            origin.y,
            size.width,
            size.height
        )
    }
}
// strings-check: end

/// Mounted volumes beside Home, with icons by card id, read off the main actor.
struct VolumeListing: @unchecked Sendable {
    var choices: [VolumeChoice]
    var icons: [String: NSImage] = [:]
    /// Why a volume or its details may be missing from `choices`.
    var issues: [VolumeDiscoveryIssue] = []
}

enum VolumeDiscoveryIssue: Hashable, Sendable {
    /// macOS returned no volume list, which differs from an empty one.
    case enumerationFailed
    /// A listed volume's details could not be read; `detail` is the system's reason.
    case detailsUnavailable(URL, detail: String)

    var message: String {
        switch self {
        case .enumerationFailed:
            ProductText.render(ProductMessage(.overview_volumes_unlisted))
        case let .detailsUnavailable(url, detail):
            ProductText.render(ProductMessage(.overview_volume_unreadable,
                arguments: ["path": url.path, "detail": detail]))
        }
    }
}

/// One volume query's answer, waited for briefly and then taken exactly once.
private final class VolumeAnswer: @unchecked Sendable {
    private let lock = NSLock()
    private let ready = DispatchSemaphore(value: 0)
    private var listing: VolumeListing?
    private var taken = false

    func deliver(_ value: VolumeListing) {
        lock.withLock { listing = value }
        ready.signal()
    }
    func wait(milliseconds: Int) -> VolumeListing? {
        guard ready.wait(timeout: .now() + .milliseconds(milliseconds)) == .success else { return nil }
        return lock.withLock { listing }
    }
    func takeOnce() -> Bool {
        lock.withLock {
            guard !taken else { return false }
            taken = true
            return true
        }
    }
}

struct VolumeChoice: Identifiable, Hashable, Sendable {
    let id: String
    let url: URL
    let name: String
    let format: String
    let capacity: UInt64?
    let available: UInt64?
    let isLocal: Bool
    let isReadOnly: Bool
    var isHome: Bool = false

    var used: UInt64? {
        guard let capacity, let available else { return nil }
        return capacity >= available ? capacity - available : 0
    }

    var capacityPresentation: VolumeCapacityPresentation {
        guard let used, let capacity else { return .unavailable }
        return .known(used: used, free: capacity - min(used, capacity), capacity: capacity)
    }
}

enum VolumeCapacityPresentation: Equatable, Sendable {
    case known(used: UInt64, free: UInt64, capacity: UInt64)
    case unavailable
}

enum VisualizationKind: String, CaseIterable, Sendable {
    case sunburst
    case treemap
}

private struct VisualizationFocusKey: FocusedValueKey {
    typealias Value = Binding<VisualizationKind>
}

extension FocusedValues {
    var visualization: Binding<VisualizationKind>? {
        get { self[VisualizationFocusKey.self] }
        set { self[VisualizationFocusKey.self] = newValue }
    }
}

/// One window's keyboard focus on the lists and buttons that keep Return and
/// Space from the menu bar's Open Selection and Quick Look, which read the
/// key window's. The model is every window's, so these are not
/// kept there: focus in one window would turn the commands off in another.
@MainActor
final class WindowKeyFocus: ObservableObject {
    /// True while the Results File Types list has keyboard focus, so Return's
    /// Open Selection opens its selected type's group page (D12 decision).
    @Published var fileTypeListFocused = false

    /// True while a Gathered list has keyboard focus, where Return and Space
    /// do nothing: the list's current row is not the shared selection.
    @Published var gatheredListFocused = false

    /// The mark of the button with keyboard focus whose rows give it Return
    /// and Space (the Gather Items toggle, the Sunburst center), or nil: Open
    /// Selection and Quick Look leave those keys to it (`PressedByReturn`).
    @Published var focusedReturnButton: UUID?
}

private struct WindowKeyFocusKey: EnvironmentKey {
    static let defaultValue: WindowKeyFocus? = nil
}

extension EnvironmentValues {
    /// The window's keyboard focus; nil outside a `RootView`.
    var windowKeyFocus: WindowKeyFocus? {
        get { self[WindowKeyFocusKey.self] }
        set { self[WindowKeyFocusKey.self] = newValue }
    }
}

enum VisualizationLaunchPolicy {
    static func initial(arguments: [String] = ProcessInfo.processInfo.arguments)
        -> VisualizationKind
    {
        arguments.contains("--start-treemap") ? .treemap : .sunburst
    }
}

extension ResultsMode {
    var label: String {
        switch self {
        case .rankedItems: ProductText.render(ProductMessage(.results_mode))
        case .fileType: ProductText.render(ProductMessage(.results_mode_file_type))
        }
    }
}

enum FileTypePresentationState: Equatable, Sendable {
    case idle
    case computing
    case ready
    case empty
    case unavailable
    case failed(String)
}

enum FileTypeRegionEmphasis: Equatable, Sendable {
    case normal
    case selected
}

enum VolumeCollectionLayout {
    static let spacing: CGFloat = 12

    /// Two columns where two cards fit side by side at their narrowest.
    static func columnCount(availableWidth: CGFloat, narrowestCard: CGFloat, usesAccessibilityTextSize: Bool) -> Int {
        guard !usesAccessibilityTextSize, availableWidth >= narrowestCard * 2 + spacing else { return 1 }
        return 2
    }

    static func rowCount(volumeCount: Int, columns: Int) -> Int {
        guard volumeCount > 0 else { return 0 }
        return (volumeCount + max(columns, 1) - 1) / max(columns, 1)
    }

    static func retainedFocus(_ focusedID: String?, in volumes: [VolumeChoice]) -> String? {
        guard let focusedID, volumes.contains(where: { $0.id == focusedID }) else { return nil }
        return focusedID
    }
}

struct PresentedProgress: Hashable, Sendable {
    let discoveredNodes: UInt64
    let completedContainers: UInt64
    let pendingContainers: UInt64
    let knownBytes: UInt64
    let issueCount: UInt64
    let issueCounts: [ScanIssueCount]

    static let initial = PresentedProgress(
        discoveredNodes: 0,
        completedContainers: 0,
        pendingContainers: 0,
        knownBytes: 0,
        issueCount: 0,
        issueCounts: []
    )

    init(
        discoveredNodes: UInt64,
        completedContainers: UInt64,
        pendingContainers: UInt64,
        knownBytes: UInt64,
        issueCount: UInt64,
        issueCounts: [ScanIssueCount] = []
    ) {
        self.discoveredNodes = discoveredNodes
        self.completedContainers = completedContainers
        self.pendingContainers = pendingContainers
        self.knownBytes = knownBytes
        self.issueCount = issueCount
        self.issueCounts = issueCounts
    }

    init(_ progress: ScanProgress) {
        self.init(
            discoveredNodes: progress.discoveredNodes,
            completedContainers: progress.completedContainers,
            pendingContainers: progress.pendingContainers,
            knownBytes: progress.knownBytes,
            issueCount: progress.issueCount,
            issueCounts: progress.issueCounts
        )
    }

    func count(for category: ScanIssueCategory) -> UInt64 {
        issueCounts.first(where: { $0.category == category })?.count ?? 0
    }
}

struct PresentedNode: Identifiable, Hashable, Sendable {
    let id: NodeID
    let parent: NodeID?
    let name: String
    let kind: NodeKind
    let bytes: UInt64
    let depth: Int
    let incomplete: Bool
    var hasHiddenDescendants = false
    var hiddenDescendantDepth = 0
    var relativeParentPath = ""
    var aggregateMemberCount = 0
}

struct GatheredFile: Identifiable, Hashable, Sendable {
    let id: NodeID
    let name: String
    let relativeParentPath: String
    let bytes: UInt64
    let kind: NodeKind

    var isDirectory: Bool {
        kind == .directory || kind == .packageDirectory
    }
}

enum GatheredFileAction: String, CaseIterable, Sendable {
    case move
    case trash
    case permanentDelete

    var label: String {
        switch self {
        case .move: ProductText.render(ProductMessage(.gathered_move))
        case .trash: ProductText.render(ProductMessage(.gathered_trash))
        case .permanentDelete: ProductText.render(ProductMessage(.gathered_delete))
        }
    }

    /// Stable accessibility identity, independent of the translated label.
    var accessibilityKey: String {
        switch self {
        case .move: "move"
        case .trash: "trash"
        case .permanentDelete: "delete"
        }
    }
}

enum GatheredFileOperationDisposition: Equatable, Sendable {
    case succeeded
    case partiallySucceeded(String)
    case skipped(String)
    case failed(String)
    case cancelled
}

struct GatheredFileOperationOutcome: Equatable, Sendable {
    let id: NodeID
    let disposition: GatheredFileOperationDisposition
}

private extension GatheredFileOperationOutcome {
    init(_ outcome: GatheredOutcome) {
        id = outcome.id
        // People read the localized message; `outcome.message` is its English diagnostic text.
        let message = outcome.localizedMessage.map { ProductText.render($0) } ?? outcome.message
        switch outcome.result {
        case .succeeded: disposition = .succeeded
        case .partial: disposition = .partiallySucceeded(message)
        case .skipped: disposition = .skipped(message)
        case .failed: disposition = .failed(message)
        case .cancelled: disposition = .cancelled
        }
    }
    var shared: GatheredOutcome {
        let status: GatheredOutcomeStatus
        let message: String
        switch disposition {
        case .succeeded: status = .succeeded; message = ""
        case .partiallySucceeded(let detail): status = .partial; message = detail
        case .skipped(let detail): status = .skipped; message = detail
        case .failed(let detail): status = .failed; message = detail
        case .cancelled: status = .cancelled; message = ""
        }
        return GatheredOutcome(id: id, result: status, message: message)
    }
}

struct GatheredFileOperationInput: Sendable {
    let id: NodeID
    let prepare: @Sendable () async throws -> Void
    let revalidate: @Sendable () async throws -> Void
    let perform: @Sendable () async throws -> Void

    init(
        id: NodeID,
        prepare: @escaping @Sendable () async throws -> Void = {},
        revalidate: @escaping @Sendable () async throws -> Void,
        perform: @escaping @Sendable () async throws -> Void
    ) {
        self.id = id
        self.prepare = prepare
        self.revalidate = revalidate
        self.perform = perform
    }
}

enum GatheredFileOperationCoordinator {
    static func run(
        _ inputs: [GatheredFileOperationInput],
        didFinish: @Sendable (Int, GatheredFileOperationOutcome) async -> Void = { _, _ in }
    ) async -> [GatheredFileOperationOutcome] {
        let sharedInputs = inputs.map { input in
            GatheredOperationInput(id: input.id, prepare: {
                try await rendered(input.prepare)
            }, revalidate: input.revalidate, perform: {
                try await rendered(input.perform)
            })
        }
        let indices = Dictionary(uniqueKeysWithValues: inputs.enumerated().map { ($0.element.id, $0.offset + 1) })
        return await GatheredOperationCoordinator.run(sharedInputs) { outcome in
            await didFinish(indices[outcome.id]!, GatheredFileOperationOutcome(outcome))
        }.map(GatheredFileOperationOutcome.init)
    }

    /// The adapter's skip, partial and failure reasons, rendered for display.
    private static func rendered(_ stage: () async throws -> Void) async throws {
        do { try await stage() }
        catch let error as MacGatheredFileError {
            throw GatheredActionError(ProductText.render(error.message),
                                      partial: error.kind == .partial, skipped: error.kind == .skipped)
        }
    }
}

private extension GatheredFileOperationDisposition {
    var changedFilesystem: Bool {
        switch self {
        case .succeeded, .partiallySucceeded: true
        case .skipped, .failed, .cancelled: false
        }
    }
}

enum GatheredFileOperationState: Equatable, Sendable {
    case idle
    case running(completed: Int, total: Int)
    case finished
}

private actor GatheredFilePreparedTarget {
    private var target: InspectionTarget?
    private var url: URL?
    private var moveExecution: MacGatheredMoveExecution?

    func store(target: InspectionTarget, url: URL) {
        self.target = target
        self.url = url
    }

    func preparedValues() throws -> (InspectionTarget, URL) {
        guard let target, let url else {
            throw QueryError.inspectionTargetUnavailable
        }
        return (target, url)
    }

    func store(moveExecution: MacGatheredMoveExecution) {
        self.moveExecution = moveExecution
    }

    func takeForExecution() throws -> (URL, MacGatheredMoveExecution?) {
        guard let url else { throw QueryError.inspectionTargetUnavailable }
        defer {
            target = nil
            self.url = nil
            moveExecution = nil
        }
        return (url, moveExecution)
    }
}

@MainActor
private final class GatheredFileDecisionController {
    private var moveDecisionForAll: MacGatheredMoveCollisionDecision?
    private var deleteApprovedForAll = false
    private var deleteSkippedForAll = false

    /// Stable identities for the alert's controls, independent of their captions.
    private static func identify(_ alert: NSAlert, buttons: [String], applyToAll: NSButton) {
        alert.window.setAccessibilityIdentifier("gather.prompt")
        for (button, key) in zip(alert.buttons, buttons) {
            button.setAccessibilityIdentifier("gather.prompt.\(key)")
        }
        applyToAll.setAccessibilityIdentifier("gather.prompt.apply-all")
    }

    /// Cancel, the last button, is the explicit default: Return,
    /// Enter and Escape answer it, and the destructive first button takes no
    /// key. The alert has no close button and a click outside does not dismiss
    /// it; any other end of the modal session answers Cancel in the callers.
    private static func runModal(_ alert: NSAlert) -> NSApplication.ModalResponse {
        // A run cancelled before its prompt shows none: it answers Cancel at once.
        if Task.isCancelled { return .cancel }
        let cancel = alert.buttons[alert.buttons.count - 1]
        alert.buttons[0].keyEquivalent = ""
        cancel.keyEquivalent = "\r"
        // A button holds one key, and the alert panel gives Escape only to a
        // button keyed to it, so Escape (key code 53) is caught here.
        let escape = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard event.window === alert.window, event.keyCode == 53 else { return event }
            cancel.performClick(nil)
            return nil
        }
        defer { if let escape { NSEvent.removeMonitor(escape) } }
        return alert.runModal()
    }

    func moveCollisionDecision(
        itemName: String,
        isDirectory: Bool,
        allowsReplace: Bool
    ) throws -> MacGatheredMoveCollisionDecision {
        if let moveDecisionForAll, allowsReplace || moveDecisionForAll != .replace {
            return moveDecisionForAll
        }

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = ProductText.render(ProductMessage(.gathered_macos_collision_title, arguments: ["name": itemName]))
        alert.informativeText = allowsReplace
            ? ProductText.render(ProductMessage(.gathered_macos_collision_explanation))
            : ProductText.render(ProductMessage(.gathered_macos_collision_no_replace))
        alert.addButton(withTitle: ProductText.render(ProductMessage(.action_replace)))
        alert.buttons[0].isEnabled = allowsReplace
        alert.addButton(withTitle: ProductText.render(ProductMessage(.action_skip)))
        alert.addButton(withTitle: ProductText.render(ProductMessage(.action_keep_both)))
        alert.addButton(withTitle: ProductText.render(ProductMessage(.action_cancel)))
        let applyToAll = NSButton(
            checkboxWithTitle: ProductText.render(ProductMessage(.gathered_macos_collision_apply_all)),
            target: nil,
            action: nil
        )
        alert.accessoryView = applyToAll
        Self.identify(alert, buttons: ["replace", "skip", "keep-both", "cancel"], applyToAll: applyToAll)

        let decision: MacGatheredMoveCollisionDecision
        switch Self.runModal(alert) {
        case .alertFirstButtonReturn:
            decision = .replace
        case .alertSecondButtonReturn:
            decision = .skip
        case .alertThirdButtonReturn:
            decision = .keepBoth
        default:
            throw CancellationError()
        }
        if applyToAll.state == .on {
            moveDecisionForAll = decision
        }
        return decision
    }

    func approvePermanentDelete(itemName: String, isDirectory: Bool) throws {
        if deleteApprovedForAll { return }
        if deleteSkippedForAll { throw MacGatheredFileError(.skipped, ProductMessage(.operation_skipped)) }

        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = ProductText.render(ProductMessage(.gathered_macos_delete_title, arguments: ["name": itemName]))
        alert.informativeText = isDirectory
            ? ProductText.render(ProductMessage(.gathered_macos_delete_directory))
            : ProductText.render(ProductMessage(.gathered_macos_delete_file))
        alert.addButton(withTitle: ProductText.render(ProductMessage(.action_delete)))
        alert.addButton(withTitle: ProductText.render(ProductMessage(.action_skip)))
        alert.addButton(withTitle: ProductText.render(ProductMessage(.action_cancel)))
        let applyToAll = NSButton(
            checkboxWithTitle: ProductText.render(ProductMessage(.gathered_macos_delete_apply_all)),
            target: nil,
            action: nil
        )
        alert.accessoryView = applyToAll
        Self.identify(alert, buttons: ["delete", "skip", "cancel"], applyToAll: applyToAll)

        switch Self.runModal(alert) {
        case .alertFirstButtonReturn:
            if applyToAll.state == .on { deleteApprovedForAll = true }
        case .alertSecondButtonReturn:
            if applyToAll.state == .on { deleteSkippedForAll = true }
            throw MacGatheredFileError(.skipped, ProductMessage(.operation_skipped))
        default:
            throw CancellationError()
        }
    }
}

enum PresentedRankedListEntry: Hashable, Sendable {
    case item(PresentedNode)
    case aggregate(NodeID)
}

enum PresentedScanState: Equatable, Sendable {
    case scanning
    case cancelling
    case complete
    case cancelled
    case failed(String)

    var label: String {
        switch self {
        case .scanning:
            ProductText.render(ProductMessage(.bridge_scanning))
        case .cancelling:
            ProductText.render(ProductMessage(.bridge_cancelling))
        case .complete:
            ProductText.render(ProductMessage(.bridge_complete))
        case .cancelled:
            ProductText.render(ProductMessage(.status_cancelled))
        case .failed:
            ProductText.render(ProductMessage(.status_failed))
        }
    }

    var symbol: String {
        switch self {
        case .scanning, .cancelling: "arrow.trianglehead.2.clockwise.rotate.90"
        case .complete: "checkmark.circle.fill"
        case .cancelled: "stop.circle.fill"
        case .failed: "exclamationmark.triangle.fill"
        }
    }
}

struct ScanTiming: Equatable, Sendable {
    let startedAt: ContinuousClock.Instant
    let endedAt: ContinuousClock.Instant?

    func elapsed(at now: ContinuousClock.Instant) -> Duration {
        startedAt.duration(to: endedAt ?? now)
    }
}

enum ElapsedTimeText {
    /// Whole seconds as a clock time in the locale's digits and separators.
    static func format(_ duration: Duration, locale: Locale = .current) -> String {
        let elapsed = Duration.seconds(max(Int64(0), duration.components.seconds))
        return elapsed.formatted(.time(pattern: elapsed >= .seconds(3_600)
            ? .hourMinuteSecond(padHourToLength: 2) : .minuteSecond(padMinuteToLength: 2)).locale(locale))
    }
}

@MainActor
final class ScanViewModel: ObservableObject {
    private static let performanceLogger = Logger(
        subsystem: "io.github.funk8bit.Diskit",
        category: "performance"
    )
    @Published private(set) var volumes: [VolumeChoice] = []
    /// Volume icons by card id, read with the volumes rather than while drawing.
    @Published private(set) var volumeIcons: [String: NSImage] = [:]
    /// Why volumes may be missing from the overview, from the last listing.
    @Published private(set) var volumeIssues: [VolumeDiscoveryIssue] = []
    /// The overview notice's lines, one per issue.
    var volumeNotice: [String] { volumeIssues.map(\.message) }
    private let volumeQuery: @Sendable (URL) -> VolumeListing
    private var volumeGeneration = 0
    @Published private(set) var scanState: PresentedScanState?
    @Published private(set) var rootName = ""
    @Published private(set) var metric: ScanMetric = .allocatedBytes
    @Published private(set) var progress = PresentedProgress.initial
    @Published private(set) var hierarchy: [PresentedNode] = [] { didSet { hierarchyIndex = nil; listedSelection = nil } }
    @Published private(set) var visualizationItems: [VisualizationItem] = [] { didSet { visualizationIndex = nil; listedSelection = nil } }
    /// Positions by ID in `hierarchy`, `visualizationItems` and `listItems`,
    /// the first of each ID, built when first asked for and emptied when their
    /// list changes, so a lookup by ID searches none of them.
    private var hierarchyIndex: [NodeID: Int]?
    private var visualizationIndex: [NodeID: Int]?
    private var listItemIndex: [NodeID: Int]?
    /// The selection `treemapModelDidChange` last looked up in `listedNode`'s
    /// lists, and whether one holds it; emptied when any of them changes.
    private var listedSelection: (node: NodeID, listed: Bool)?
    @Published private(set) var visualizationRevision = Revision(rawValue: 0)
    @Published private(set) var sunburstSegments: [SunburstSegment] = [] {
        didSet {
            sunburstSegmentStyles = Dictionary(uniqueKeysWithValues: sunburstSegments.lazy.map {
                ($0.id, SunburstStyle(branch: $0.branch, depth: $0.node.depth))
            })
        }
    }
    /// The Results list's row colours, one per segment, built when the
    /// segments change rather than per body.
    private(set) var sunburstSegmentStyles: [NodeID: SunburstStyle] = [:]
    /// `refresh(scan:ticket:)`'s lookups, held across refreshes and emptied
    /// after each use, keeping their capacity. Nothing suspends
    /// between filling one and its last use, so no other refresh sees it filled.
    private var refreshNodesByID: [NodeID: PresentedNode] = [:]
    private var refreshListItemsByID: [NodeID: PresentedNode] = [:]
    private var refreshSunburstOriginals: [NodeID: VisualizationItem] = [:]
    private var refreshDepthOriginals: [NodeID: VisualizationItem] = [:]
    /// What the last publication made from its presentation page alone. The
    /// next refresh hands the page to the scanner, which returns it
    /// unprojected while its scan, revision and arguments are unchanged; the
    /// publication then reuses these parts, as `FrontendSession` does.
    private var heldPresentation: HeldPresentation?
    private struct HeldPresentation {
        let page: ScanPresentationPage
        let visualization: VisualizationProjectionPage
        let catalog: AggregateCatalog
        let items: [VisualizationItem]
        let hierarchy: [PresentedNode]
        let listItems: [PresentedNode]
        let rankedEntries: [PresentedRankedListEntry]
        let segments: [SunburstSegment]
        let breadcrumbs: [PresentedNode]
        let aggregates: [SmallObjectAggregate]
        /// The Results file-type scope, its represented nodes made once per
        /// page rather than at each request.
        let fileTypeScope: FileTypeScope
    }
    @Published private(set) var listItems: [PresentedNode] = [] { didSet { listItemIndex = nil; listedSelection = nil } }
    @Published private(set) var rankedListEntries: [PresentedRankedListEntry] = []
    @Published private var initialVolumeStatistics: VolumeStatistics?
    @Published private var capacitySummary: ScanSummary?

    // Match Linux: volume accounting is visible only at the scan root in Ranked Items.
    // The scanner supplies statistics only for eligible, single-volume roots.
    var capacityPresentation: CapacityPresentation? {
        CapacityPresentation.make(
            initial: initialVolumeStatistics,
            reconciliation: capacitySummary?.unaccountedSpace,
            discoveredBytes: capacitySummary?.root.aggregateBytes ?? progress.knownBytes,
            state: snapshotIsStale ? .stale : (capacitySummary?.state ?? .active),
            metric: metric, wholeVolumeFocus: focusedNode.rawValue == 0 && resultsMode == .rankedItems,
            rootComplete: capacitySummary?.root.completeness == .complete
        )
    }
    @Published private(set) var breadcrumbs: [PresentedNode] = []
    @Published private(set) var focusedNode = NodeID(rawValue: 0)
    @Published private(set) var actionError: String?
    /// Why the last folder rescan failed; the earlier results stay shown.
    @Published private(set) var rescanError: String?
    @Published private(set) var scanWarnings: [EntryIssue] = []
    @Published private(set) var snapshotIsStale = false
    /// What changed after presentation, once the snapshot is stale.
    @Published private(set) var staleCause: SnapshotStaleCause?
    /// The scan whose completed result has been acknowledged as presented.
    private var presentedScan: ScanID?
    /// The stale line: "Snapshot stale — <cause>" once the cause is known.
    var staleStatusText: String {
        ProductText.render(staleCause?.statusLine ?? ProductMessage(.status_stale))
    }
    /// The cause in full and what staleness means, for help and accessibility.
    var staleStatusHelp: String {
        let help = ProductText.render(ProductMessage(.status_stale_help))
        guard let staleCause else { return help }
        return ProductText.render(staleCause.message) + "\n" + help
    }
    @Published private(set) var liveVisualizationPaused = false
    @Published private(set) var scanTiming: ScanTiming?
    /// Not `@Published`: its setter copies the navigation history at each
    /// navigation, which appends to it in place. Each change sends
    /// `objectWillChange` first; a selection's change comes from
    /// `selectedNode`'s `didSet`, after that property's own send.
    private var productSession = ProductSession()
    var resultsMode: ResultsMode { productSession.resultsMode }
    @Published private(set) var resultsFileTypes = FileTypeState()
    var fileTypeState: FileTypePresentationState {
        switch resultsFileTypes.phase {
        case .inactive: .idle
        case .computing: .computing
        case .ready: .ready
        case .empty: .empty
        case .unavailable: .unavailable
        case .failed: .failed(resultsFileTypes.error.map { ProductText.render($0) } ?? "")
        }
    }
    var fileTypeRows: [FileTypeRow] { resultsFileTypes.histogram?.rows ?? [] }
    var fileTypeTotalAllocatedBytes: UInt64 { resultsFileTypes.histogram?.totalAllocatedBytes ?? 0 }
    var selectedFileType: String? {
        resultsFileTypes.selectedType.isEmpty ? nil : resultsFileTypes.selectedType
    }
    /// The Gathered list and the run's outcomes are not `@Published`: its setter
    /// copies the whole collection for every change made in place, such as an
    /// append. Each change sends `objectWillChange` itself and edits them in
    /// place.
    private(set) var gatheredFiles: [GatheredFile] = [] { didSet { gatheredVersion &+= 1 } }
    @Published private(set) var gatheredOperationState: GatheredFileOperationState = .idle
    private(set) var gatheredOperationOutcomes: [NodeID: GatheredFileOperationDisposition] = [:]
    @Published var gatherModeEnabled = false
    /// Not `@Published`, which sends a change for every write: the selection
    /// held, written again, sends nothing and applies nothing; a new one sends
    /// `objectWillChange` before it is stored, then applies to the session
    /// and the tree once.
    var selectedNode: NodeID? {
        willSet { if newValue != selectedNode { objectWillChange.send() } }
        didSet {
            guard selectedNode != oldValue else { return }
            productSession.apply(.select(selectedNode))
            if treemapWorkspaceActive { treemapTree.select(selectedNode) }
        }
    }
    @Published var treemapWorkspaceActive = false
    private var treemapConsumers: Set<UUID> = []
    lazy var treemapTree: TreemapTreeModel = {
        let model = TreemapTreeModel(service: service)
        model.didChange = { [weak self] in self?.treemapModelDidChange(coverage: $0) }
        return model
    }()
    lazy var treemapTypes: TreemapTypesModel = {
        let model = TreemapTypesModel(service: service)
        // It tells a new graph alone, which the coverage query reads.
        model.didChange = { [weak self] in self?.treemapModelDidChange(coverage: true) }
        return model
    }()
    private var navigation: NavigationState {
        get { productSession.navigation }
        set { objectWillChange.send(); productSession.navigation = newValue }
    }
    /// A Smaller Objects group's member page, which Results lists in place of
    /// the ranked items, as on GTK and KDE.
    @Published private(set) var aggregateExpansion = AggregateExpansion()
    private var aggregateCatalog: AggregateCatalog? { didSet { hierarchyAggregateRegions = nil } }
    /// Each hierarchy group's scanner ID by its display ID, the first of each,
    /// built when first asked for and emptied by a new catalog.
    private var hierarchyAggregateRegions: [UInt32: NodeID]?
    /// The open member page's group, by its display ID.
    var memberPageGroup: NodeID? {
        aggregateExpansion.context.map { NodeID(rawValue: $0.group.displayID) }
    }
    /// The open member page's rows.
    @Published private(set) var memberPageItems: [PresentedNode] = [] { didSet { listedSelection = nil } }
    @Published var followLinks = false
    @Published var crossVolumes = false

    // Derived alongside each presentation revision so passive SwiftUI updates
    // (notably List scrolling/layout) never rebuild hierarchy-wide aggregates.
    @Published private(set) var listAggregates: [SmallObjectAggregate] = [] {
        didSet {
            listAggregateIndex.removeAll(keepingCapacity: true)
            for (index, aggregate) in listAggregates.enumerated() where listAggregateIndex[aggregate.id] == nil {
                listAggregateIndex[aggregate.id] = index
            }
        }
    }
    /// Each ranked group's position by ID, the first of each ID, refilled in
    /// its kept capacity at every change of `listAggregates`.
    private var listAggregateIndex: [NodeID: Int] = [:]
    /// The ranked group with this ID, found through the index.
    func listAggregate(_ id: NodeID) -> SmallObjectAggregate? {
        listAggregateIndex[id].map { listAggregates[$0] }
    }
    var listSortAscending: Bool { productSession.rankedSort.ascending }

    /// The app tests query the scan through it.
    let service = ScanService()
    private let scanRootToken: @Sendable (URL) -> ScanRootToken
    private var scanID: ScanID?
    /// Advanced synchronously on every start and on Overview. `scanID` stays the
    /// scanner's previous scan, for `replacing:`, until a new start's handle arrives.
    private var scanAttempt: UInt64 = 0
    /// The current attempt is still awaiting its scanner handle.
    private var startPending = false
    /// Cancel was pressed before that handle arrived; the start forwards it.
    private var startCancelRequested = false
    /// The open folder is being read again, and this is what its rescan's
    /// state, progress and timing hide until it ends; the results shown
    /// throughout are the earlier ones.
    private var folderRescan: FolderRescan?
    private struct FolderRescan {
        let scanState: PresentedScanState?
        let progress: PresentedProgress
        let timing: ScanTiming?
    }
    /// The results' revision after the last folder rescan: a change notice up
    /// to it is judged there already.
    private var rescannedRevision = Revision(rawValue: 0)
    /// The revision of the last change notice.
    private var staleRevision = Revision(rawValue: 0)
    /// The state of the results shown, whatever a folder rescan is doing.
    private var resultsState: PresentedScanState? { folderRescan?.scanState ?? scanState }
    var chartScanIdentity: ScanID? { scanID }
    /// Starts a chosen folder's scan once the running one has ended (D27).
    private var chosenFolderTask: Task<Void, Never>?
    private var eventTask: Task<Void, Never>?
    private var refreshTask: Task<Void, Never>?
    private var refreshScheduler: RefreshScheduler
    /// The focus and sort of the shown `rankedListEntries`.
    private var rankedListOrder: (focus: NodeID, ascending: Bool)?
    private var rootURL: URL?
    private var sourceVolume: VolumeChoice?
    private let quickLookController = QuickLookController()
    private let homeDirectory: () -> URL
    private let openURL: (URL) -> Bool
    private let continuousClock = ContinuousClock()
    private var memoryPressureSource: (any DispatchSourceMemoryPressure)?
    private var fileTypeTask: Task<Void, Never>?
    private var fileTypesByRegion: [NodeID: Set<String>] = [:]
    /// Its collections answer membership by lookup, so the charts
    /// and rows ask them per item; no copy of their IDs is refilled per change.
    private var gatheredSession = GatheredSessionState() {
        didSet { gatheredVersion &+= 1 }
    }
    /// Changes with every change of what the gathered marks read: the session,
    /// both coverages and the gathered files. The map's paint cache
    /// keeps its gathered shades and outlines for one value.
    private(set) var gatheredVersion: UInt64 = 0
    private var gatherPreparationSequence: UInt64 = 0
    /// Advances with Clear, the start of a run and a new scan, which end
    /// every Gather click still pending, as on the other clients (`bindGather`).
    private var gatherClickGeneration: UInt64 = 0
    private(set) var gatherPreparationTask: Task<Void, Never>?
    @Published private(set) var gatheringPending = false
    /// Not `@Published`, which sends a change for every write: the coverage
    /// held, written again (each refresh with nothing gathered writes both
    /// empty), sends nothing and advances no `gatheredVersion`. A new one sends
    /// `objectWillChange` and advances the version before it is stored, with
    /// one comparison per write.
    private var gatheredCoverage: Set<NodeID> = [] {
        willSet { if newValue != gatheredCoverage { objectWillChange.send(); gatheredVersion &+= 1 } }
    }
    private var operatedCoverage: Set<NodeID> = [] {
        willSet { if newValue != operatedCoverage { objectWillChange.send(); gatheredVersion &+= 1 } }
    }
    /// `refreshGatheredCoverageNow`'s nodes, held across calls and emptied
    /// after each. The filled set leaves this property for the
    /// query, so it is empty while the query suspends.
    private var coverageNodes: Set<NodeID> = []
    private var coverageTask: Task<Void, Never>?
    private var coverageGeneration: UInt64 = 0
    private var gatheredOperationTask: Task<Void, Never>?

    var canGoBack: Bool { scanState != nil && navigation.canGoBack }
    var canGoForward: Bool { scanState != nil && navigation.canGoForward }
    var canGoToParent: Bool { breadcrumbs.count > 1 }
    var canInspectSelection: Bool {
        guard scanID != nil, let selectedNode, let node = presentedNode(with: selectedNode) else { return false }
        return ItemActionEligibility(node: node.id, kind: node.kind,
            synthetic: node.aggregateMemberCount > 0, gathering: gatheredSession.running).inspect
    }
    private var scanActions: ScanActionEligibility {
        let phase: ProductScanPhase = switch scanState {
        case nil: .idle
        case .scanning: .scanning
        case .cancelling: .cancelling
        case .complete: snapshotIsStale ? .stale : .completed
        case .cancelled: .cancelled
        case .failed: .failed
        }
        // Overview retains the previous URL for native lifetime management, but
        // does not expose that old scan as a rescan target.
        return ScanActionEligibility(phase: phase,
            hasRoot: scanState != nil && rootURL != nil, gathering: gatheredSession.running)
    }
    var canCancel: Bool { scanActions.cancel }
    var canRescan: Bool { scanActions.rescan }
    private var gatheredScanState: CoreScanState? {
        guard scanID != nil, rootURL != nil, scanState == .complete else { return nil }
        return snapshotIsStale ? .stale : .completed
    }
    var canRunGatheredOperation: Bool {
        !gatheringPending && gatheredSession.canRun(scanState: gatheredScanState)
    }
    /// The Gather Items toggle: enabled once a scan shows results, never on
    /// the overview or while a Gather run is in progress (D19 decision).
    var canToggleGatherMode: Bool { scanState != nil && !gatheredSession.running }
    var focusedName: String { breadcrumbs.last?.name ?? rootName }
    var focusedBytes: UInt64 { hierarchy.first?.bytes ?? progress.knownBytes }
    var scanDisplayPath: String { rootURL?.path ?? "" }

    /// `components` below the folder in view, joined onto its full display
    /// path; empty components are skipped (D14 hover paths).
    func displayPath(belowFocus components: [String]) -> String {
        let parts = (breadcrumbs.dropFirst().map(\.name) + components).filter { !$0.isEmpty }
        guard !parts.isEmpty else { return scanDisplayPath }
        return scanDisplayPath + (scanDisplayPath.hasSuffix("/") ? "" : "/") + parts.joined(separator: "/")
    }

    nonisolated static func kindText(_ kind: NodeKind) -> String {
        let key: ProductMessageKey = switch kind {
        case .directory: .item_kind_directory
        case .packageDirectory: .item_kind_package
        case .regularFile: .item_kind_file
        case .symbolicLink: .item_kind_link
        case .other: .item_kind_other
        }
        return ProductText.render(ProductMessage(key))
    }

    /// The hover callout of a Sunburst item, or of the folder in view for its
    /// center (D14): name, kind and size,
    /// then the full path; a group says it has no path instead.
    func chartCallout(_ id: NodeID) -> ChartCalloutText? {
        func callout(_ name: String, _ kind: String, _ bytes: UInt64, _ path: String) -> ChartCalloutText {
            ChartCalloutText(name: name, detail: ProductText.render(ProductMessage(.chart_callout_detail,
                arguments: ["kind": kind, "size": ByteText.format(bytes)])), path: path)
        }
        if treemapTypes.state.enabled, let node = treemapTypes.graphNode(id.rawValue) {
            let name = node.nameMessage.map { ProductText.render($0) } ?? node.name
            guard let member = node.member else {
                return callout(name, ProductText.render(ProductMessage(.item_kind_fileTypeGroup)), node.bytes,
                    workspaceText("workspace.detail-type"))
            }
            return callout(name, Self.kindText(.regularFile), node.bytes,
                displayPath(belowFocus: [member.relativeParentPath, member.name]))
        }
        if id == focusedNode {
            return callout(focusedName, Self.kindText(breadcrumbs.last?.kind ?? .directory), focusedBytes,
                displayPath(belowFocus: []))
        }
        guard let item = visualizationItem(id) else { return nil }
        if item.aggregateMemberCount > 0 {
            return callout(AppText.smallerObjectsAccessibilityLabel(count: item.aggregateMemberCount),
                ProductText.render(ProductMessage(.item_kind_aggregate)), item.weight,
                workspaceText("workspace.detail-aggregate"))
        }
        // The ancestry runs from the folder in view to the item itself. Each
        // name comes through the items' index, not from a names dictionary of
        // every item built per callout.
        return callout(item.node.name, Self.kindText(item.node.kind), item.weight,
            displayPath(belowFocus: item.ancestry.dropFirst().compactMap { visualizationItem($0)?.node.name }))
    }

    var metricLabel: String {
        metric == .providerReportedBytes
            ? ProductText.render(ProductMessage(.metric_reported))
            : ProductText.render(ProductMessage(.metric_allocated))
    }
    var permissionDeniedCount: UInt64 { progress.count(for: .permissionDenied) }
    var scanHasEnded: Bool {
        guard let resultsState else { return false }
        return switch resultsState {
        case .complete, .cancelled, .failed: true
        case .scanning, .cancelling: false
        }
    }
    var resultIsComplete: Bool { resultsState == .complete && (folderRescan?.progress ?? progress).issueCount == 0 }
    var recoverableIOCodes: [Int32] {
        Array(Set(scanWarnings.compactMap { issue in
            if case let .recoverableIO(code) = issue { return code }
            return nil
        })).sorted()
    }

    init(refreshPolicy: RefreshPolicy = .macOS, scanRootToken: @escaping @Sendable (URL) -> ScanRootToken = {
#if DEBUG
        // The DEBUG log shows each scan's enumeration and metadata split
        // (`logScanStageTimings`), which the adapter measures only when asked.
        return MacMetadataAdapter(splitsStageTimings: true).scanRootToken(atPath: $0.path)
#else
        return MacMetadataAdapter().scanRootToken(atPath: $0.path)
#endif
    }, homeDirectory: @escaping () -> URL = { FileManager.default.homeDirectoryForCurrentUser },
        openURL: @escaping (URL) -> Bool = { NSWorkspace.shared.open($0) },
        volumeQuery: @escaping @Sendable (URL) -> VolumeListing = ScanViewModel.mountedVolumes) {
        self.homeDirectory = homeDirectory
        self.openURL = openURL
        self.volumeQuery = volumeQuery
        self.refreshScheduler = RefreshScheduler(policy: refreshPolicy)
        self.scanRootToken = scanRootToken
        reloadVolumes()
        startMemoryPressureMonitoring()
    }

    deinit {
        eventTask?.cancel()
        refreshTask?.cancel()
        fileTypeTask?.cancel()
        gatheredOperationTask?.cancel()
        gatherPreparationTask?.cancel()
        coverageTask?.cancel()
        memoryPressureSource?.cancel()
    }

    private func startMemoryPressureMonitoring() {
        let source = DispatchSource.makeMemoryPressureSource(
            eventMask: [.warning, .critical],
            queue: .main
        )
        source.setEventHandler { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, let event = self.memoryPressureSource?.data else { return }
                let level: MemoryPressureLevel = event.contains(.critical) ? .critical : .warning
                await self.service.handleMemoryPressure(level)
            }
        }
        memoryPressureSource = source
        source.activate()
    }

    /// Mounted volumes and their icons. A hung network mount can block their
    /// resource values and icons, so this runs off the main actor.
    nonisolated static func mountedVolumes(home: URL) -> VolumeListing {
        let keys: Set<URLResourceKey> = [
            .volumeNameKey, .volumeLocalizedFormatDescriptionKey,
            .volumeTotalCapacityKey, .volumeAvailableCapacityKey,
            .volumeIsLocalKey, .volumeIsReadOnlyKey,
        ]
        var listing = volumeListing(
            home: home,
            mounted: FileManager.default.mountedVolumeURLs(
                includingResourceValuesForKeys: Array(keys),
                options: [.skipHiddenVolumes]
            ),
            choice: { url in
                let values = try url.resourceValues(forKeys: keys)
                return VolumeChoice(
                    id: url.path,
                    url: url,
                    name: values.volumeName ?? url.lastPathComponent,
                    format: values.volumeLocalizedFormatDescription
                        ?? ProductText.render(ProductMessage(.volume_mounted)),
                    capacity: values.volumeTotalCapacity.map(UInt64.init),
                    available: values.volumeAvailableCapacity.map(UInt64.init),
                    isLocal: values.volumeIsLocal ?? false,
                    isReadOnly: values.volumeIsReadOnly ?? false
                )
            },
            isMounted: isMountPoint
        )
        for url in [home] + listing.choices.map(\.url) {
            listing.icons[url.path] = NSWorkspace.shared.icon(forFile: url.path)
        }
        return listing
    }

    /// Sorts the mounted volumes beside Home and records why any is missing or
    /// lacks details.
    nonisolated static func volumeListing(
        home: URL,
        mounted: [URL]?,
        choice: (URL) throws -> VolumeChoice,
        isMounted: (URL) -> Bool?
    ) -> VolumeListing {
        guard let mounted else { return VolumeListing(choices: [], issues: [.enumerationFailed]) }
        var choices: [VolumeChoice] = []
        var issues: [VolumeDiscoveryIssue] = []
        for url in mounted where url.standardizedFileURL != home.standardizedFileURL {
            do {
                choices.append(try choice(url))
            } catch {
                switch isMounted(url) {
                case false?:
                    continue // Unmounted since it was listed: gone, not a failure.
                case true?:
                    // Still mounted there, so its card can scan it; its details stay unknown.
                    choices.append(VolumeChoice(
                        id: url.path, url: url, name: url.lastPathComponent,
                        format: ProductText.render(ProductMessage(.volume_mounted)),
                        capacity: nil, available: nil, isLocal: false, isReadOnly: false))
                case nil:
                    break // Whether its URL is still that volume is unknown: no card.
                }
                issues.append(.detailsUnavailable(url, detail: error.localizedDescription))
            }
        }
        choices.sort { lhs, rhs in
            if lhs.url.path == "/" { return true }
            if rhs.url.path == "/" { return false }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
        return VolumeListing(choices: choices, issues: issues)
    }

    /// Whether a volume is still mounted at `url`; nil when that cannot be told.
    nonisolated static func isMountPoint(_ url: URL) -> Bool? {
        url.withUnsafeFileSystemRepresentation { path -> Bool? in
            guard let path else { return nil }
            var info = statfs()
            guard statfs(path, &info) == 0 else {
                // Gone or replaced by a file: unmounted, as an eject leaves it.
                return errno == ENOENT || errno == ENOTDIR ? false : nil
            }
            return withUnsafeBytes(of: &info.f_mntonname) { mountPoint in
                strcmp(path, mountPoint.baseAddress!.assumingMemoryBound(to: CChar.self)) == 0
            }
        }
    }

    func reloadVolumes() {
        let home = homeDirectory()
        let homeChoice = VolumeChoice(
            id: home.path, url: home,
            name: ProductText.render(ProductMessage(.overview_home)),
            format: "", capacity: nil, available: nil,
            isLocal: true, isReadOnly: false, isHome: true
        )
        volumeGeneration &+= 1
        let generation = volumeGeneration
        let answer = VolumeAnswer()
        let query = volumeQuery
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let listing = query(home)
            answer.deliver(listing)
            Task { @MainActor [weak self] in
                guard let self, self.volumeGeneration == generation, answer.takeOnce() else { return }
                self.applyVolumes(listing, home: homeChoice)
            }
        }
        // A normal answer arrives within this wait, so the overview is shown
        // once rather than Home alone and then a reflow under the pointer and
        // focus; a hung mount holds the main actor no longer than this.
        if let listing = answer.wait(milliseconds: 250), answer.takeOnce() {
            applyVolumes(listing, home: homeChoice)
        } else {
            volumes = [homeChoice]
            volumeIssues = []
        }
    }

    private func applyVolumes(_ listing: VolumeListing, home: VolumeChoice) {
        volumes = [home] + listing.choices
        volumeIcons = listing.icons
        volumeIssues = listing.issues
    }

    func scanVolume(_ volume: VolumeChoice) {
        beginScan(url: volume.url, volume: volume.isHome ? nil : volume)
    }

    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.title = ProductText.render(ProductMessage(.chooser_macos_title))
        panel.prompt = ProductText.render(ProductMessage(.volume_scan))
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        scanChosenFolder(url)
    }

    var canChooseFolder: Bool { !gatheredSession.running }

    /// Scans a chosen folder in place of what is shown; a running scan is
    /// cancelled first, and the folder's starts once it has ended (D27).
    private func scanChosenFolder(_ url: URL) {
        chosenFolderTask?.cancel()
        chosenFolderTask = nil
        guard scanState == .scanning || scanState == .cancelling else {
            replaceScan(with: url)
            return
        }
        cancel()
        let states = $scanState.values
        chosenFolderTask = Task { [weak self] in
            for await state in states where state != .scanning && state != .cancelling { break }
            guard !Task.isCancelled else { return }
            self?.replaceScan(with: url)
        }
    }

    private func replaceScan(with url: URL) {
        guard canChooseFolder else { return }
        eventTask?.cancel()
        eventTask = nil
        scanState = nil
        beginScan(url: url, volume: nil)
    }

    func beginScan(url: URL, volume: VolumeChoice?) {
        // Only a local file URL names a folder to scan; a dropped web URL does not.
        guard scanState == nil, url.isFileURL else { return }
        scanAttempt &+= 1
        startPending = true
        startCancelRequested = false
        scanTiming = ScanTiming(startedAt: continuousClock.now, endedAt: nil)
        rootName = volume?.name ?? (url.lastPathComponent.isEmpty ? url.path : url.lastPathComponent)
        rootURL = url
        sourceVolume = volume
        focusedNode = NodeID(rawValue: 0)
        objectWillChange.send()
        productSession.apply(.resetScan(nil))
        // Nothing gathered first: the Treemap resets then start no coverage
        // query for it to cancel. It clears all `clearGatheredFiles` does.
        resetGatheredOperationState()
        treemapTree.reset()
        treemapTypes.reset()
        breadcrumbs = []
        actionError = nil
        rescanError = nil
        rescannedRevision = Revision(rawValue: 0)
        staleRevision = Revision(rawValue: 0)
        scanWarnings = []
        snapshotIsStale = false
        staleCause = nil
        liveVisualizationPaused = false
        refreshTask?.cancel()
        refreshTask = nil
        refreshScheduler.reset()
        heldPresentation = nil
        initialVolumeStatistics = nil
        capacitySummary = nil
        resetAggregateExpansion()
        listAggregates = []
        rankedListEntries = []
        hierarchy = []
        visualizationItems = []
        visualizationRevision = Revision(rawValue: 0)
        sunburstSegments = []
        listItems = []
        selectedNode = nil
        gatherModeEnabled = false
        discardFileTypePresentation()
        progress = Self.startingProgress
        scanState = .scanning
        let request = scanRequest(url)
        let replacement = scanID
        eventTask = Task { [weak self] in
            guard let self else { return }
            do {
                let handle = try await service.startScan(request, replacing: replacement)
                initialVolumeStatistics = handle.initialVolumeStatistics
                scanID = handle.id
                startPending = false
                // Cancel pressed during the start, or a cancelled start task, ends the new scan at once.
                if startCancelRequested || Task.isCancelled { await service.cancelScan(handle.id) }
                objectWillChange.send()
                productSession.apply(.resetScan(handle.id))
                for await event in handle.events {
                    if Task.isCancelled { return }
                    await receive(event, scan: handle.id)
                }
            } catch {
                startPending = false
                finishScanTiming()
                scanState = .failed(Self.describe(error))
            }
        }
    }

    private static let startingProgress = PresentedProgress(
        discoveredNodes: 0,
        completedContainers: 0,
        pendingContainers: 1,
        knownBytes: 0,
        issueCount: 0,
        issueCounts: []
    )

    private func scanRequest(_ url: URL) -> ScanRequest {
#if DEBUG
        // The DEBUG log shows each scan's stages (`logScanStageTimings`),
        // which the scanner measures only when asked.
        let measuresStageTimings = true
#else
        let measuresStageTimings = false
#endif
        return ScanRequest(
            root: scanRootToken(url),
            linkPolicy: followLinks ? .followWithinRoot : .doNotFollow,
            mountPolicy: crossVolumes ? .crossMountedVolumes : .stayInRootScope,
            measuresStageTimings: measuresStageTimings
        )
    }

    func cancel() {
        guard canCancel else { return }
        scanState = .cancelling
        // Until the start's handle arrives, scanID names no scan or the previous one.
        guard !startPending, let scanID else { startCancelRequested = true; return }
        Task { await service.cancelScan(scanID) }
    }

    /// Volumes acts once a scan has ended, and outside a Gather run (D23).
    var canReturnToOverview: Bool {
        scanState != nil && scanState != .scanning && scanState != .cancelling && !gatheredSession.running
    }

    func returnToOverview() {
        guard canReturnToOverview else { return }
        scanAttempt &+= 1
        eventTask?.cancel()
        eventTask = nil
        refreshTask?.cancel()
        refreshTask = nil
        refreshScheduler.reset()
        heldPresentation = nil
        discardFileTypePresentation()
        scanState = nil
        // As in `beginScan`: nothing gathered before the Treemap resets.
        resetGatheredOperationState()
        treemapTree.reset()
        treemapTypes.reset()
        objectWillChange.send()
        productSession.apply(.resetScan(nil))
        selectedNode = nil
        scanTiming = nil
        resetAggregateExpansion()
        listAggregates = []
        rankedListEntries = []
        hierarchy = []
        visualizationItems = []
        visualizationRevision = Revision(rawValue: 0)
        sunburstSegments = []
        listItems = []
        gatherModeEnabled = false
        initialVolumeStatistics = nil
        capacitySummary = nil
        scanWarnings = []
        snapshotIsStale = false
        staleCause = nil
        liveVisualizationPaused = false
        reloadVolumes()
    }

    /// Reads the open folder again and puts what is there now in place of its
    /// contents in the results, which stay shown meanwhile with their focus
    /// and history; at the top of the scan, scans it anew.
    func rescan() {
        guard canRescan, let rootURL else { return }
        if focusedNode.rawValue != 0, let scanID {
            rescanFolder(focusedNode, of: scanID, under: rootURL)
            return
        }
        let volume = sourceVolume
        eventTask?.cancel()
        eventTask = nil
        scanState = nil
        beginScan(url: rootURL, volume: volume)
    }

    private func rescanFolder(_ folder: NodeID, of scan: ScanID, under root: URL) {
        startPending = true
        startCancelRequested = false
        rescanError = nil
        folderRescan = FolderRescan(scanState: scanState, progress: progress, timing: scanTiming)
        scanTiming = ScanTiming(startedAt: continuousClock.now, endedAt: nil)
        progress = Self.startingProgress
        scanState = .scanning
        // Only Cancel ends it: a new scan, a dropped folder and the overview
        // all wait for it, as for any scan. `eventTask` goes on hearing of
        // changes to the results.
        Task { [weak self] in
            guard let self else { return }
            var failure: (any Error)?
            do {
                let target = try await service.unverifiedTarget(scan: scan, node: folder)
                let request = scanRequest(try Self.url(of: target, under: root))
                let handle = try await service.rescanFolder(folder, of: scan, request)
                startPending = false
                if startCancelRequested { await service.cancelScan(handle.id) }
                // The stream stays open after the scan's end.
                events: for await event in handle.events {
                    switch event {
                    case let .started(value): progress = PresentedProgress(value.progress)
                    case let .changed(value): progress = PresentedProgress(value.progress)
                    case let .finished(value):
                        logScanStageTimings(value.stageTimings)
                        try await finishFolderRescan(folder, of: scan)
                        return
                    case let .failed(value):
                        failure = value.error
                        break events
                    case .cancelled: break events
                    case .snapshotInvalidated: break
                    }
                }
            } catch {
                failure = error
            }
            // Cancelled or failed, the results are as they were.
            startPending = false
            guard let earlier = folderRescan else { return }
            folderRescan = nil
            progress = earlier.progress
            scanTiming = earlier.timing
            scanState = earlier.scanState
            rescanError = failure.map(Self.describe)
        }
    }

    /// The results now hold the folder's new contents: keeps what still names
    /// something in them.
    private func finishFolderRescan(_ folder: NodeID, of scan: ScanID) async throws {
        var known: [NodeID: UInt64] = [:]
        var named: Set<NodeID> = []
        var overview: ScanOverview
        // Browsing goes on meanwhile: look up again what it added.
        repeat {
            named = navigation.nodes.union(gatheredSession.collection.items.map(\.id))
                .union(gatheredSession.mutated.items.map(\.id))
            overview = try await service.overview(scan)
            known = try await service.sizes(of: named, in: scan)
        } while !navigation.nodes.isSubset(of: named)
            || !gatheredSession.collection.items.allSatisfy { named.contains($0.id) }
        let earlier = folderRescan
        folderRescan = nil
        rescannedRevision = overview.summary.revision

        var dropped: [NodeID] = []
        gatheredSession.leave(folder: folder, bytes: known) { dropped.append($0) }
        publishGatheredChange(added: nil, dropped: dropped)
        let files = gatheredSession.collection.items.map {
            GatheredFile(id: $0.id, name: $0.name, relativeParentPath: $0.relativeParentPath,
                         bytes: $0.bytes, kind: $0.kind)
        }
        if files != gatheredFiles { objectWillChange.send(); gatheredFiles = files }
        // Preparations under way were turned away.
        if gatheringPending { gatheringPending = false }

        var kept = navigation
        kept.retain(Set(known.keys), rescanned: folder)
        navigation = kept
        if focusedNode != kept.focus {
            resetAggregateExpansion()
            focusedNode = kept.focus
        }
        selectedNode = kept.selection
        prepareForFileTypeScopeChange()

        progress = PresentedProgress(overview.progress)
        scanWarnings = overview.warnings
        // A notice newer than the results read here still stands.
        if staleRevision <= overview.summary.revision {
            snapshotIsStale = overview.summary.state == .stale
            staleCause = overview.staleCause
        }
        finishScanTiming()
        switch overview.summary.state {
        case .completed, .stale: scanState = .complete
        default: scanState = earlier?.scanState
        }
        requestRefresh(scan: scan, request: .immediate)
    }

    /// Scans one local folder dropped on the window (D10 decision): from the
    /// overview, or in place of the results whenever Rescan could run, so
    /// never during a scan or a Gather run. A file or an unreadable URL does
    /// nothing.
    func scanDroppedFolder(_ url: URL) -> Bool {
        guard url.isFileURL, scanState == nil || canRescan,
              (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true else { return false }
        replaceScan(with: url)
        return true
    }

    func select(_ node: PresentedNode, activate: Bool) {
        PointerEventDiagnostics.shared.log(
            "model select node=\(node.id.rawValue)"
                + " name=\(node.name.debugDescription)"
                + " kind=\(String(describing: node.kind))"
                + " activate=\(activate)"
                + " focused=\(focusedNode.rawValue)"
        )
        selectedNode = node.id
        guard activate else { return }
        // The shared activation opens a Smaller Objects group's member page.
        if node.aggregateMemberCount > 0 {
            openMemberPage(node.id)
            return
        }
        objectWillChange.send()
        if productSession.apply(.activate(node.id, parent: node.parent, kind: node.kind,
                               context: navigation.context)) == .navigationChanged {
            applyHistoricalFocus()
        }
    }

    func canGather(_ node: PresentedNode) -> Bool {
        ItemActionEligibility(node: node.id, kind: node.kind,
            synthetic: node.aggregateMemberCount > 0, gathering: gatheredSession.running,
            directlyGathered: isGathered(node.id), covered: isInGatheredSubtree(node.id)).gather
    }

    func canGather(at id: NodeID) -> Bool {
        presentedNode(with: id).map(canGather) ?? false
    }

    func isGathered(_ id: NodeID) -> Bool { gatheredSession.collection.contains(id) }

    func isInGatheredSubtree(_ id: NodeID) -> Bool {
        isGathered(id) || gatheredCoverage.contains(id)
    }

    /// Drawn under a gathered folder, so both charts shade it; a
    /// gathered item keeps its outline instead, and an operated one its fill.
    func isShadedAsGathered(_ id: NodeID) -> Bool {
        gatheredCoverage.contains(id) && !isGathered(id) && !isOperated(id)
    }

    /// A Smaller Objects group stands for files of its folder, so it is shaded
    /// when that folder is gathered or shaded.
    func isShadedAsGathered(_ node: PresentedNode) -> Bool {
        guard node.aggregateMemberCount > 0 else { return isShadedAsGathered(node.id) }
        return node.parent.map { isInGatheredSubtree($0) } ?? false
    }

    /// The return value acknowledges queued input. Retained preparation is ordered;
    /// the shared session accepts or rejects the result against its captured epoch.
    @discardableResult
    func toggleGather(_ node: PresentedNode) -> Bool {
        guard canGather(node) else { return false }
        return toggleGather(at: node.id)
    }

    /// A toggle of `id` without selecting it, bound to the collection as it
    /// is now, for a Gather click to run after the double-click interval and
    /// an item menu's Gather entry to run at once. It toggles nothing, and
    /// returns false, once Clear, a run or a new scan has come between, or
    /// once `id` has been added or removed another way, as by Remove: the
    /// other clients cancel a pending Gather click on Clear and Run, and the
    /// removed item's on Remove.
    func bindGather(at id: NodeID) -> () -> Bool {
        let generation = gatherClickGeneration, gathered = isGathered(id)
        return { [weak self] in
            guard let self, gatherClickGeneration == generation, isGathered(id) == gathered else { return false }
            return toggleGather(at: id, selectingTarget: false)
        }
    }

    @discardableResult
    func toggleGather(at id: NodeID, selectingTarget: Bool = true) -> Bool {
        guard let scan = scanID, scanState != nil, id.rawValue != 0,
              !gatheredSession.running else { return false }
        if let node = presentedNode(with: id), !canGather(node) { return false }
        if selectingTarget { selectedNode = id }
        let epoch = gatheredSession.epoch
        let prior = gatherPreparationTask
        gatheringPending = true
        gatherPreparationSequence &+= 1
        let sequence = gatherPreparationSequence
        gatherPreparationTask = Task { [weak self, service] in
            await prior?.value
            guard let self, !Task.isCancelled, scanID == scan,
                  scanState != nil, gatheredSession.epoch == epoch else { return }
            do {
                let item: GatheredItem
                // Only a gathered item is searched for.
                if isGathered(id), let retained = gatheredSession.collection.items.first(where: { $0.id == id }) {
                    item = retained
                } else {
                    let details = try await service.details(scan: scan, node: id)
                    let target = try await service.inspectionTarget(scan: scan, node: id)
                    item = GatheredItem(id: id, name: details.displayName,
                        relativeParentPath: target.relativePathComponents.dropLast()
                            .map { String(decoding: $0, as: UTF8.self) }.joined(separator: "/"),
                        bytes: details.record.aggregateBytes, kind: details.record.kind,
                        ancestry: details.ancestry)
                }
                // The IDs the toggle takes out: the item, or a new folder's
                // gathered descendants.
                var dropped: [NodeID] = []
                guard !Task.isCancelled, scanID == scan, scanState != nil,
                      gatheredSession.toggle(item, epoch: epoch, dropped: { dropped.append($0) }) else { return }
                publishGatheredChange(added: isGathered(id) ? item : nil, dropped: dropped)
                await refreshGatheredCoverageNow()
            } catch {
                guard !Task.isCancelled, scanID == scan, gatheredSession.epoch == epoch else { return }
                actionError = Self.describe(error)
            }
        }
        let pending = gatherPreparationTask
        // Queue completion itself so a rejected/no-op request also releases Run.
        gatherPreparationTask = Task { [weak self] in
            await pending?.value
            guard let self, gatheredSession.epoch == epoch,
                  gatherPreparationSequence == sequence else { return }
            gatheringPending = false
        }
        return true
    }

    /// Keeps the Gathered list and the outcomes in step with the collection
    /// after a change, in place: the IDs that left (`dropped`) go, and the item
    /// that joined is appended, as the collection does. An outcome is kept
    /// exactly while its item is in the collection, so only those that left
    /// lose theirs. One `objectWillChange` and one list change per change.
    private func publishGatheredChange(added: GatheredItem?, dropped: [NodeID]) {
        guard added != nil || !dropped.isEmpty else { return }
        objectWillChange.send()
        func update(_ files: inout [GatheredFile]) {
            if dropped.count == 1 {
                files.removeAll { $0.id == dropped[0] }
            } else if !dropped.isEmpty {
                let gone = Set(dropped)
                files.removeAll { gone.contains($0.id) }
            }
            if let item = added {
                files.append(GatheredFile(id: item.id, name: item.name,
                    relativeParentPath: item.relativeParentPath, bytes: item.bytes, kind: item.kind))
            }
        }
        update(&gatheredFiles)
        for id in dropped { gatheredOperationOutcomes[id] = nil }
    }

    /// A refused removal (a run going) changes nothing. A removal of an item
    /// not gathered still advances the epoch, turning away the preparations
    /// under way, as the shared session's does, but changes nothing the marks
    /// read: no `gatheredVersion` advance and no coverage refresh.
    func removeGatheredFile(_ id: NodeID) {
        guard !gatheredSession.running else { return }
        let present = isGathered(id), version = gatheredVersion
        gatheredSession.remove(id)
        if gatheringPending { gatheringPending = false }
        // The epoch is the only change, which no mark reads.
        guard present else { gatheredVersion = version; return }
        publishGatheredChange(added: nil, dropped: [id])
        refreshGatheredCoverage()
    }

    /// A refused clear (a run going) changes nothing. One with nothing shown
    /// to clear still turns away the preparations under way, as the shared
    /// session's does, but changes nothing the marks read.
    /// Outcomes belong to collection items, and `completed` never passes `total`.
    func clearGatheredFiles() {
        guard !gatheredSession.running else { return }
        gatherClickGeneration &+= 1
        let shown = !gatheredSession.collection.items.isEmpty || gatheredSession.total != 0
            || gatheredSession.errorMessage != nil || !gatheredCoverage.isEmpty
            || !gatheredFiles.isEmpty || !gatheredOperationOutcomes.isEmpty
        let version = gatheredVersion
        gatheredSession.clear()
        gatherPreparationTask?.cancel(); gatherPreparationTask = nil
        if gatheringPending { gatheringPending = false }
        // The epoch is the only change, which no mark reads.
        guard shown else { gatheredVersion = version; return }
        gatheredCoverage = []
        if !gatheredFiles.isEmpty || !gatheredOperationOutcomes.isEmpty {
            objectWillChange.send()
            gatheredFiles.removeAll(keepingCapacity: true)
            gatheredOperationOutcomes.removeAll(keepingCapacity: true)
        }
        refreshGatheredCoverage()
    }

    func isOperated(_ id: NodeID) -> Bool {
        gatheredSession.mutated.contains(id) || operatedCoverage.contains(id)
    }

    /// Each change of the Treemap tree or type model. The menus' and the
    /// navigation bar's Open, Quick Look and Reveal observe only this model,
    /// and find a selection that none of its lists holds among the tree's rows
    /// or the type graph's members (`canInspectSelection`): with such a
    /// selection, the change is sent as this model's, as the coverage's writes
    /// of the value held sent it for every change before. The
    /// selection is looked up in the lists only when it or they have changed.
    /// `coverage` tells a change of the tree's row IDs or of the type graph,
    /// all the coverage query reads of these models: a selection, an
    /// expansion that loads no rows or a type emphasis leaves the query
    /// running. Those are also all `canInspectSelection` reads of
    /// them (a tree row's presence, a graph member), so no other change is
    /// sent; a change of the selection or the lists sends its own.
    private func treemapModelDidChange(coverage: Bool) {
        guard coverage else { return }
        if let selectedNode {
            if listedSelection?.node != selectedNode {
                listedSelection = (selectedNode, listedNode(with: selectedNode) != nil)
            }
            if listedSelection?.listed == false { objectWillChange.send() }
        }
        refreshGatheredCoverage()
    }

    /// Project only materialized native rows; ancestry and inclusion are queried
    /// from the retained scanner, including directories above the current view.
    func refreshGatheredCoverage() {
        coverageTask?.cancel()
        coverageGeneration &+= 1
        if gatheredSession.collection.items.isEmpty && gatheredSession.mutated.items.isEmpty {
            // Dropped once cancelled, so later refreshes cancel nothing.
            coverageTask = nil
            gatheredCoverage = []; operatedCoverage = []; return
        }
        coverageTask = Task { [weak self] in await self?.refreshGatheredCoverageNow() }
    }

    private func refreshGatheredCoverageNow() async {
        coverageGeneration &+= 1
        let generation = coverageGeneration
        let collection = gatheredSession.collection
        let mutated = gatheredSession.mutated
        // Empty collections cover nothing: no query, and no nodes gathered for one.
        guard let scan = scanID, scanState != nil,
              !collection.items.isEmpty || !mutated.items.isEmpty else {
            gatheredCoverage = []; operatedCoverage = []; return
        }
        coverageNodes.formUnion(hierarchy.lazy.map(\.id))
        coverageNodes.formUnion(listItems.lazy.map(\.id))
        coverageNodes.formUnion(visualizationItems.lazy.map { $0.node.id })
        coverageNodes.formUnion(treemapTree.rows.keys)
        // Every member drawn, the type overview's included, so the
        // charts can shade those under a gathered folder.
        // The model's graph, made once per change of what it reads, rather
        // than another made here.
        coverageNodes.formUnion((treemapTypes.graph?.nodes ?? []).lazy.compactMap { $0.member?.id })
        coverageNodes.formUnion(collection.items.lazy.map(\.id))
        // The query takes the set as it is, with no array made from it. An
        // overlapping refresh finds the property empty while this one suspends;
        // the emptied storage comes back afterwards unless a larger one has.
        var nodes: Set<NodeID> = []
        swap(&nodes, &coverageNodes)
        defer {
            nodes.removeAll(keepingCapacity: true)
            if nodes.capacity > coverageNodes.capacity { swap(&nodes, &coverageNodes) }
        }
        do {
            // One query and one walk answer both; an empty collection is not walked for.
            let coverage = try await service.gatheredCoverage(scan: scan, nodes: nodes,
                                                              gathered: collection, operated: mutated)
            guard !Task.isCancelled, scanID == scan, scanState != nil,
                  coverageGeneration == generation else { return }
            gatheredCoverage = Set(coverage.gathered); operatedCoverage = Set(coverage.operated)
        } catch { /* A replaced scan has no coverage to deliver. */ }
    }

    func gatheredOperationDisposition(
        for id: NodeID
    ) -> GatheredFileOperationDisposition? {
        gatheredOperationOutcomes[id]
    }

    func runGatheredOperation(_ action: GatheredFileAction) {
        guard canRunGatheredOperation else { return }
        // Run ends a Gather click still pending, before any folder prompt.
        gatherClickGeneration &+= 1

        let destination: URL?
        if action == .move {
            let panel = NSOpenPanel()
            panel.title = ProductText.render(ProductMessage(.gathered_macos_destination_title))
            panel.prompt = ProductText.render(ProductMessage(.gathered_macos_move_here))
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.canCreateDirectories = true
            panel.allowsMultipleSelection = false
            guard panel.runModal() == .OK, let selectedDestination = panel.url else { return }
            destination = selectedDestination
        } else {
            destination = nil
        }
        runGatheredOperation(action, destination: destination)
    }

    func runGatheredOperation(
        _ action: GatheredFileAction,
        destination: URL?
    ) {
        guard canRunGatheredOperation,
              action != .move || destination != nil else { return }
        guard let scanID, let rootURL else { return }
        guard let run = gatheredSession.begin(scanState: gatheredScanState) else { return }
        let files = gatheredFiles
        let service = service
        let decisions = GatheredFileDecisionController()
        // Keep Both names copies in the UI language, as Finder does.
        let copyNames = (suffix: ProductText.render(ProductMessage(.operation_copy_suffix)),
                         number: ProductText.render(ProductMessage(.operation_copy_number)))
        objectWillChange.send()
        gatheredOperationOutcomes = [:]
        gatheredOperationState = .running(completed: 0, total: files.count)
        actionError = nil

        gatheredOperationTask?.cancel()
        gatheredOperationTask = Task { [weak self] in
            let inputs = files.map { file in
                let prepared = GatheredFilePreparedTarget()
                return GatheredFileOperationInput(
                    id: file.id,
                    prepare: {
                        let target = try await service.inspectionTarget(
                            scan: scanID,
                            node: file.id
                        )
                        try await target.revalidate()
                        let url = try MacGatheredFileActions.url(
                            for: target,
                            under: rootURL
                        )
                        await prepared.store(target: target, url: url)
                        switch action {
                        case .move:
                            guard let destination else {
                                throw QueryError.inspectionTargetUnavailable
                            }
                            let execution = try await MacGatheredFileActions.prepareMove(
                                url,
                                to: destination,
                                sourceIsDirectory: file.isDirectory,
                                copyNames: copyNames
                            ) { itemName, isDirectory, allowsReplace in
                                try await decisions.moveCollisionDecision(
                                    itemName: itemName,
                                    isDirectory: isDirectory,
                                    allowsReplace: allowsReplace
                                )
                            }
                            await prepared.store(moveExecution: execution)
                        case .trash:
                            break
                        case .permanentDelete:
                            try await decisions.approvePermanentDelete(
                                itemName: file.name,
                                isDirectory: file.isDirectory
                            )
                        }
                    },
                    revalidate: {
                        let (target, _) = try await prepared.preparedValues()
                        try await target.revalidate()
                    },
                    perform: {
                        let (source, moveExecution) = try await prepared.takeForExecution()
                        switch action {
                        case .move:
                            guard let moveExecution else {
                                throw QueryError.inspectionTargetUnavailable
                            }
                            try await MacGatheredFileActions.executeMove(
                                source,
                                execution: moveExecution
                            )
                        case .trash:
                            try await MacGatheredFileActions.moveToTrash(source)
                        case .permanentDelete:
                            try await MacNativeGatheredFileOperation
                                .permanentlyDeleteConfirmed(source)
                        }
                    }
                )
            }
            _ = await GatheredFileOperationCoordinator.run(
                inputs,
                didFinish: { completed, outcome in
                    let mutated = await MainActor.run { () -> Bool in
                        guard let self, self.scanID == scanID,
                              self.gatheredSession.record(outcome.shared, run: run) else { return false }
                        // In place: the outcomes aren't `@Published`, so no copy per outcome.
                        self.objectWillChange.send()
                        self.gatheredOperationOutcomes[outcome.id] = outcome.disposition
                        self.gatheredOperationState = .running(
                            completed: completed,
                            total: inputs.count
                        )
                        guard outcome.disposition.changedFilesystem else { return false }
                        self.refreshGatheredCoverage()
                        return true
                    }
                    // The app's own identity-revalidated change stales the
                    // result whatever its size.
                    if mutated { await service.filesystemOperationDidMutate(scanID) }
                }
            )
            guard let self, self.scanID == scanID, self.gatheredSession.epoch == run else { return }
            await self.refreshGatheredCoverageNow()
            guard self.scanID == scanID, self.gatheredSession.epoch == run else { return }
            self.gatheredSession.finish(run: run)
            self.gatheredOperationState = .finished
            self.gatheredOperationTask = nil
        }
    }

    func cancelGatheredOperation() {
        gatheredOperationTask?.cancel()
    }

    private func resetGatheredOperationState() {
        gatheredOperationTask?.cancel()
        gatheredOperationTask = nil
        gatheredOperationState = .idle
        // For the outcomes here and the Gathered list below, which aren't `@Published`.
        objectWillChange.send()
        gatheredOperationOutcomes = [:]
        gatheredSession.reset()
        gatherClickGeneration &+= 1
        gatherPreparationTask?.cancel(); gatherPreparationTask = nil
        gatheringPending = false
        // Dropped once cancelled, so no later refresh cancels it again.
        coverageTask?.cancel(); coverageTask = nil; coverageGeneration &+= 1
        gatheredFiles = []; gatheredCoverage = []; operatedCoverage = []
    }

    func canOpenView(at id: NodeID) -> Bool {
        presentedNode(with: id).map(canOpenView) ?? false
    }

    /// For a caller that holds the node, such as a Results row, so no search
    /// finds it again.
    func canOpenView(_ node: PresentedNode) -> Bool {
        NavigationState.canOpenView(node: node.id, parent: node.parent, kind: node.kind,
            focus: focusedNode, synthetic: node.aggregateMemberCount > 0)
    }

    func activateTypeGroup(_ id: NodeID) {
        guard let type = treemapTypes.graph?.groupTarget(id.rawValue) else { return }
        treemapTypes.selectGroup(type)
    }

    /// A file-type group menu's first entry (D7 decision): nil for any other
    /// node; otherwise whether it closes the open group page, and whether it
    /// acts (the overview's Other types remainder has no page of its own).
    func typeGroupMenu(_ id: NodeID) -> (closes: Bool, enabled: Bool)? {
        guard let type = treemapTypes.graph?.groupTarget(id.rawValue) else { return nil }
        let closes = treemapTypes.graph?.selectedType.isEmpty == false
        return (closes, closes || !type.isEmpty)
    }

    /// Runs the entry `typeGroupMenu` describes.
    func openOrCloseTypeGroup(_ id: NodeID) {
        guard let entry = typeGroupMenu(id), entry.enabled else { return }
        if entry.closes { treemapTypes.selectGroup("") } else { activateTypeGroup(id) }
    }

    func selectSunburstItem(_ node: PresentedNode, activate: Bool) {
        if treemapTypes.state.enabled {
            if treemapTypes.graph?.groupTarget(node.id.rawValue) != nil {
                if activate { activateTypeGroup(node.id) }
                else { selectedNode = node.id }
                return
            }
            guard let member = treemapTypes.member(node.id) else { return }
            select(member, activate: activate)
        } else { select(node, activate: activate) }
    }

    func openView(at id: NodeID) {
        guard canOpenView(at: id),
              let node = presentedNode(with: id) else { return }
        select(node, activate: true)
    }

    /// The first list holding `id`, in this order. The long lists are found
    /// through their indexes; a member page holds at most one page.
    private func presentedNode(with id: NodeID) -> PresentedNode? {
        listedNode(with: id)
            ?? treemapTree.rows[id].map(Self.presentTreeRow)
            ?? treemapTypes.member(id)
            ?? listAggregate(id).map(Self.present)
    }

    /// `presentedNode`'s lists ahead of the Treemap models', which this model
    /// publishes.
    private func listedNode(with id: NodeID) -> PresentedNode? {
        memberPageItems.first(where: { $0.id == id })
            ?? Self.position(of: id, in: hierarchy, index: &hierarchyIndex, id: \.id).map { hierarchy[$0] }
            ?? Self.position(of: id, in: listItems, index: &listItemIndex, id: \.id).map { listItems[$0] }
            ?? visualizationItem(id)?.node
    }

    /// The chart item with this ID, the first of its ID, found through the
    /// items' index.
    func visualizationItem(_ id: NodeID) -> VisualizationItem? {
        Self.position(of: id, in: visualizationItems, index: &visualizationIndex, id: \.id).map { visualizationItems[$0] }
    }

    /// `id`'s first position in `items`, through `index`, which is built from
    /// `items` when empty; its owner empties it whenever `items` changes.
    private static func position<Item>(of id: NodeID, in items: [Item], index: inout [NodeID: Int]?,
                                       id itemID: KeyPath<Item, NodeID>) -> Int? {
        if index == nil {
            index = Dictionary(items.indices.lazy.map { (items[$0][keyPath: itemID], $0) },
                uniquingKeysWith: { first, _ in first })
        }
        return index?[id]
    }

    /// Opens a Smaller Objects group's member page, by its display ID, in
    /// Ranked Items only, as on GTK and KDE; an open page returns to page 1.
    @discardableResult
    func openMemberPage(_ id: NodeID) -> Bool {
        guard resultsMode == .rankedItems, let catalog = aggregateCatalog, catalog.scan == scanID,
              catalog.focus == focusedNode,
              catalog.descriptors.contains(where: { $0.displayID == id.rawValue }) else { return false }
        return changeMemberPage { aggregateExpansion.open(displayID: id.rawValue) }
    }

    /// Closes the open member page; false when none is open.
    @discardableResult
    func closeMemberPage() -> Bool {
        guard aggregateExpansion.context != nil else { return false }
        return changeMemberPage { aggregateExpansion.close(); return true }
    }

    /// A Smaller Objects group menu's first entry (D6): nil for any
    /// other node; otherwise whether it collapses the group's open page, and
    /// whether it acts (Ranked Items only).
    func smallerObjectsMenu(_ id: NodeID) -> (collapses: Bool, enabled: Bool)? {
        guard presentedNode(with: id)?.aggregateMemberCount ?? 0 > 0 else { return nil }
        return (memberPageGroup == id, resultsMode == .rankedItems)
    }

    /// Runs the entry `smallerObjectsMenu` describes: Collapse or Expand.
    func toggleMemberPage(_ id: NodeID) {
        if memberPageGroup == id { closeMemberPage() } else { openMemberPage(id) }
    }

    func setAggregatePage(_ page: Int) {
        guard let context = aggregateExpansion.context else { return }
        changeMemberPage { aggregateExpansion.open(displayID: context.group.displayID, page: page) }
    }

    /// Runs `change`, an accepted open, page or close, and returns its result.
    /// Opening, paging and closing keep the selection; a member listed on the
    /// page being left gives way to its group (D6 decision, as GTK and KDE's
    /// shared `showAggregatePage`). The page shown, asked for again, is not
    /// left: its member stays selected, and its rows are neither bound nor
    /// loaded again.
    @discardableResult
    private func changeMemberPage(_ change: () -> Bool) -> Bool {
        let shown = (aggregateExpansion.context, aggregateExpansion.page, aggregateExpansion.state)
        let group = selectedNode.flatMap { selected in
            memberPageItems.contains(where: { $0.id == selected }) ? memberPageGroup : nil
        }
        guard change() else { return false }
        guard (aggregateExpansion.context, aggregateExpansion.page, aggregateExpansion.state) != shown else { return true }
        if let group { selectedNode = group }
        bindAggregateMembers()
        loadAggregateMembers()
        return true
    }

    private func resetAggregateExpansion() {
        aggregateCatalog = nil
        // `@Published` sends a change for each mutating call: a closed page,
        // closed again, would change only a generation no request holds.
        if aggregateExpansion.context != nil { aggregateExpansion.close() }
        bindAggregateMembers()
    }

    /// A write sends a change even of the rows held, as each new page and
    /// focus change wrote a closed page's empty rows again.
    private func bindAggregateMembers() {
        let members = aggregateExpansion.members.map(Self.present)
        if members != memberPageItems { memberPageItems = members }
    }

    func setListSortAscending(_ ascending: Bool) {
        objectWillChange.send()
        guard productSession.apply(.setRankedSort(ascending ? .smallestFirst : .largestFirst))
                == .refreshRankedItems else { return }
        refreshCurrentFocus()
    }

    func setResultsMode(_ mode: ResultsMode) {
        objectWillChange.send()
        guard productSession.apply(.setResultsMode(mode)) == .resultsModeChanged else {
            if mode == .fileType { requestFileTypeHistogramIfEligible() }
            return
        }
        if mode != .fileType { resultsFileTypes.select(type: "", page: 0) }
        // Member pages belong to Ranked Items, as on GTK and KDE.
        if mode == .fileType { closeMemberPage() }
        resultsFileTypes.setEnabled(mode == .fileType)
        if mode == .fileType {
            requestFileTypeHistogramIfEligible()
        }
    }

    /// A File Types row click selects the type, and a repeat click keeps it
    /// (D12 decision).
    func selectFileType(_ type: String) {
        guard fileTypeState == .ready, fileTypeRows.contains(where: { $0.type == type }) else { return }
        resultsFileTypes.select(type: type, page: 0)
    }

    /// A File Types row double-click also opens the type's group page where
    /// the chart has one: while the charts group by file type (D12 decision).
    func openFileTypePage(_ type: String) {
        selectFileType(type)
        guard treemapTypes.graph != nil,
              treemapTypes.state.histogram?.rows.contains(where: { $0.type == type }) == true else { return }
        treemapTypes.selectGroup(type)
    }

    /// Only the selected type is emphasised; types scrolled out of the list
    /// are not lightened.
    /// The mode and phase come first, so outside a ready File Types list no
    /// segment or block looks for its region, and the phase is read without
    /// rendering a failure's text.
    func fileTypeRegionEmphasis(for node: NodeID) -> FileTypeRegionEmphasis {
        guard resultsMode == .fileType, resultsFileTypes.phase == .ready else { return .normal }
        // Regions carry scanner IDs; a Smaller Objects group shows its display ID.
        if hierarchyAggregateRegions == nil {
            var regions: [UInt32: NodeID] = [:]
            for descriptor in aggregateCatalog?.descriptors ?? [] where descriptor.origin == .hierarchy {
                if regions[descriptor.displayID] == nil { regions[descriptor.displayID] = descriptor.aggregateID }
            }
            hierarchyAggregateRegions = regions
        }
        let region = hierarchyAggregateRegions?[node.rawValue] ?? node
        guard let types = fileTypesByRegion[region] else {
            return .normal
        }
        if let selectedFileType, types.contains(selectedFileType) {
            return .selected
        }
        return .normal
    }

    private func loadAggregateMembers() {
        // `@Published` sends a change for each mutating call: take the request
        // from a copy, stored only when one was pending.
        var expansion = aggregateExpansion
        guard let request = expansion.takeRequest() else { return }
        aggregateExpansion = expansion
        Task {
            let context = request.context
            let result = try? await service.smallObjectMembers(
                scan: context.scan, focusedNode: context.focus,
                parent: context.group.parent, aggregateID: context.group.aggregateID,
                pageSize: AggregateExpansion.pageSize, pageIndex: request.page,
                fractionThreshold: context.group.fraction, expectedRevision: context.revision)
            guard aggregateExpansion.complete(request, result: result) else { return }
            bindAggregateMembers()
        }
    }

    /// Open Selection's state in a window whose keyboard focus is `focus`.
    func canActivateSelection(focus: WindowKeyFocus?) -> Bool {
        focus?.focusedReturnButton == nil
            && (selectedNode != nil || (focus?.fileTypeListFocused == true && selectedFileType != nil))
    }

    func activateSelection(focus: WindowKeyFocus? = nil) {
        if focus?.fileTypeListFocused == true, let selectedFileType {
            openFileTypePage(selectedFileType)
            return
        }
        guard let selectedNode else { return }
        if treemapTypes.graph?.groupTarget(selectedNode.rawValue) != nil {
            activateTypeGroup(selectedNode)
            return
        }
        guard let node = presentedNode(with: selectedNode) else { return }
        select(node, activate: true)
    }

    func navigate(to node: NodeID) {
        navigate(to: node, retainingSelection: nil)
    }

    func goToParent() {
        objectWillChange.send()
        guard productSession.apply(.parent) == .navigationChanged else { return }
        applyHistoricalFocus()
    }

    func goBack() {
        guard canGoBack else { return }
        objectWillChange.send()
        guard productSession.apply(.back) == .navigationChanged else { return }
        applyHistoricalFocus()
    }

    func goForward() {
        guard canGoForward else { return }
        objectWillChange.send()
        guard productSession.apply(.forward) == .navigationChanged else { return }
        applyHistoricalFocus()
    }

    func openSelection() {
        guard canInspectSelection, let selectedNode else { return }
        openInApplication(at: selectedNode)
    }

    func openInApplication(at node: NodeID) {
        inspect(node: node) { [weak self] url in
            guard let self else { return }
            if !openURL(url) {
                actionError = ProductText.render(ProductMessage(.inspection_unavailable))
            }
        }
    }

    func quickLookSelection() {
        guard let selectedNode else { return }
        quickLook(at: selectedNode)
    }

    func revealSelection() {
        guard let selectedNode else { return }
        reveal(at: selectedNode)
    }

    func quickLook(at node: NodeID) {
        inspect(node: node) { [quickLookController] url in quickLookController.present(url) }
    }

    func reveal(at node: NodeID) {
        inspect(node: node) { url in NSWorkspace.shared.activateFileViewerSelecting([url]) }
    }

    func dismissActionError() { actionError = nil }
    func dismissRescanError() { rescanError = nil }

    func openFullDiskAccessSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") else { return }
        NSWorkspace.shared.open(url)
    }

    private func navigate(to node: NodeID, retainingSelection: NodeID?) {
        objectWillChange.send()
        guard productSession.apply(.navigate(node, retainingSelection: retainingSelection)) == .navigationChanged else { return }
        applyHistoricalFocus()
    }

    private func applyHistoricalFocus() {
        resetAggregateExpansion()
        prepareForFileTypeScopeChange()
        focusedNode = navigation.focus
        // The session already holds the navigation's selection: the mirror
        // changes nothing when the model holds it too.
        selectedNode = navigation.selection
        if treemapWorkspaceActive, let scanID {
            treemapTree.synchronize(scan: scanID, root: focusedNode,
                revision: visualizationRevision, selection: selectedNode)
        }
        if let scanID {
            treemapTypes.synchronize(scan: scanID, root: focusedNode, revision: visualizationRevision, complete: resultsState == .complete)
        }
        refreshCurrentFocus()
    }

    /// Reload the tree's scope after a reported failure, at the current revision.
    func retryTreemapTree() {
        guard treemapWorkspaceActive, let scanID else { return }
        treemapTree.retry(scan: scanID, root: focusedNode, revision: visualizationRevision, selection: selectedNode)
    }

    /// Run the workspace's failed file-type query again for the current scope.
    func retryTreemapTypes() {
        guard let scanID else { return }
        treemapTypes.retry()
        treemapTypes.synchronize(scan: scanID, root: focusedNode, revision: visualizationRevision,
            complete: resultsState == .complete)
    }

    func selectTreeNode(_ id: NodeID) {
        guard let row = treemapTree.rows[id] else { return }
        clickTreemapNode(row.record.id)
    }

    /// `selectedNode`'s `didSet` applies the click to the session, once. As
    /// any write of the selection held, a repeat click changes nothing here;
    /// the tree unselects its row itself.
    func clickTreemapNode(_ id: NodeID) {
        selectedNode = id
    }

    private static func presentTreeRow(_ row: TreeRow) -> PresentedNode {
        PresentedNode(id: row.record.id, parent: row.record.parent, name: row.displayName,
            kind: row.record.kind, bytes: row.record.aggregateBytes, depth: 0,
            incomplete: isIncomplete(row.record.completeness), hasHiddenDescendants: row.hasChildren,
            hiddenDescendantDepth: 0, relativeParentPath: "")
    }

    /// Every window shares this model: the shared tree runs while any window
    /// shows Treemap, and stops when the last one leaves or closes.
    func updateTreemapWorkspace(_ active: Bool, consumer: UUID) {
        if active { treemapConsumers.insert(consumer) } else { treemapConsumers.remove(consumer) }
        guard treemapWorkspaceActive == treemapConsumers.isEmpty else { return }
        updateTreemapWorkspace(!treemapConsumers.isEmpty)
    }

    func updateTreemapWorkspace(_ active: Bool) {
        treemapWorkspaceActive = active
        if !active { treemapTree.suspend() }
        if active, let scanID {
            if let projection = heldPresentation?.visualization { treemapTypes.updateProjection(projection) }
            treemapTree.synchronize(scan: scanID, root: focusedNode,
                revision: visualizationRevision, selection: selectedNode)
            treemapTypes.synchronize(scan: scanID, root: focusedNode, revision: visualizationRevision, complete: resultsState == .complete)
        }
    }

    private func prepareForFileTypeScopeChange() {
        // Invalidate even while Results is hidden: an old query must not refill
        // the cache after navigation away and back to the same root.
        fileTypeTask?.cancel()
        fileTypeTask = nil
        resultsFileTypes.invalidateScope()
        fileTypesByRegion = [:]
    }

    private func refreshCurrentFocus() {
        guard let scanID else { return }
        requestRefresh(scan: scanID, request: .immediate)
    }

    private static func url(of target: InspectionTarget, under root: URL) throws -> URL {
        var url = root
        for bytes in target.relativePathComponents {
            guard !bytes.isEmpty, !bytes.contains(0), !bytes.contains(47),
                  bytes != [46], bytes != [46, 46] else {
                throw QueryError.inspectionTargetUnavailable
            }
            let component = bytes.withUnsafeBufferPointer { buffer in
                FileManager.default.string(
                    withFileSystemRepresentation: buffer.baseAddress!,
                    length: buffer.count
                )
            }
            url.appendPathComponent(component, isDirectory: false)
        }
        return url
    }

    func inspect(node: NodeID, perform: @escaping @MainActor (URL) -> Void) {
        guard let scanID, let rootURL else { return }
        let attempt = scanAttempt
        actionError = nil
        Task {
            do {
                let target = try await service.inspectionTarget(scan: scanID, node: node)
                try await target.revalidate()
                let url = try Self.url(of: target, under: rootURL)
                guard self.scanAttempt == attempt, self.scanID == scanID, self.scanState != nil else { return }
                perform(url)
            } catch {
                guard self.scanAttempt == attempt, self.scanID == scanID, self.scanState != nil else { return }
                actionError = ProductText.render(ProductMessage(.inspection_macos_item_changed))
            }
        }
    }

    private func receive(_ event: ScanEvent, scan: ScanID) async {
        switch event {
        case let .started(value):
            metric = value.metric
            progress = PresentedProgress(value.progress)
            requestRefresh(scan: scan, request: .immediate)
        case let .changed(value):
            progress = PresentedProgress(value.progress)
            requestRefresh(scan: scan, request: .progress(nodes: value.progress.discoveredNodes))
        case let .finished(value):
            progress = PresentedProgress(value.progress)
            scanWarnings = value.warnings
            logScanStageTimings(value.stageTimings)
            finishScanTiming()
            scanState = .complete
            requestRefresh(scan: scan, request: .immediate)
        case let .cancelled(value):
            progress = PresentedProgress(value.progress)
            scanWarnings = value.warnings
            logScanStageTimings(value.stageTimings)
            finishScanTiming()
            scanState = .cancelled
            requestRefresh(scan: scan, request: .immediate)
        case let .failed(value):
            progress = PresentedProgress(value.progress)
            scanWarnings = value.warnings
            logScanStageTimings(value.stageTimings)
            finishScanTiming()
            scanState = .failed(Self.describe(value.error))
            requestRefresh(scan: scan, request: .immediate)
        case let .snapshotInvalidated(invalidation):
            guard invalidation.revision > rescannedRevision else { return }
            staleRevision = invalidation.revision
            snapshotIsStale = true
            staleCause = invalidation.cause
            prepareForFileTypeScopeChange()
            requestRefresh(scan: scan, request: .immediate)
        }
    }

    private func logScanStageTimings(_ timings: ScanStageTimings) {
#if DEBUG
        let message = "scan stages enumeration=\(timings.directoryEnumeration) "
            + "metadata=\(timings.adapterMetadata) "
            + "insertion=\(timings.storeInsertion) "
            + "events=\(timings.eventDelivery) "
            + "reconciliation=\(timings.terminalReconciliation) "
            + "cancelDrain=\(String(describing: timings.cancellationDrain)) "
            + "directories=\(timings.enumeratedDirectories) "
            + "nodes=\(timings.insertedNodes) "
            + "eventsBeforeTerminal=\(timings.deliveredEventsBeforeTerminal)"
        Self.performanceLogger.info("\(message, privacy: .public)")
#endif
    }

    private func finishScanTiming() {
        guard let scanTiming, scanTiming.endedAt == nil else { return }
        self.scanTiming = ScanTiming(
            startedAt: scanTiming.startedAt,
            endedAt: continuousClock.now
        )
    }

    private func requestRefresh(scan: ScanID, request: RefreshScheduler.Request) {
        let ticket = refreshScheduler.request(request)
        // A write of the value held sends a change too.
        if liveVisualizationPaused != refreshScheduler.paused { liveVisualizationPaused = refreshScheduler.paused }
        if let ticket {
            startRefresh(scan: scan, ticket: ticket)
        } else if refreshScheduler.paused {
            refreshTask?.cancel()
            refreshTask = nil
        }
    }

    // Native tasks execute shared scheduling decisions; ticket acceptance owns
    // cancellation, coalescing and late-result rejection across scan replacement.
    private func startRefresh(scan: ScanID, ticket: RefreshTicket) {
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in
            guard let self else { return }
            if ticket.delay > .zero {
                do { try await Task.sleep(for: ticket.delay) }
                catch { return }
            }
            guard !Task.isCancelled, self.scanID == scan,
                  self.refreshScheduler.begin(ticket) else { return }
            await self.refresh(scan: scan, ticket: ticket)
            guard self.refreshScheduler.accepts(ticket) else { return }
            self.refreshTask = nil
            let next = self.refreshScheduler.complete(ticket)
            if self.liveVisualizationPaused != self.refreshScheduler.paused {
                self.liveVisualizationPaused = self.refreshScheduler.paused
            }
            if let next { self.startRefresh(scan: scan, ticket: next) }
        }
    }

    private func refresh(scan: ScanID, ticket: RefreshTicket) async {
        let requestedFocus = focusedNode
        let requestedAscending = listSortAscending
        do {
            let mappingClock = ContinuousClock()
            let requestStarted = mappingClock.now
            let page = try await service.presentation(
                scan: scan,
                focusedNode: requestedFocus,
                visibleDepth: 12,
                listVisibleDepth: 3,
                hierarchySmallObjectFractionThreshold: 0.0001,
                listPageSize: 1_000,
                listAscending: requestedAscending,
                reusing: heldPresentation?.page
            )
            guard !Task.isCancelled, refreshScheduler.accepts(ticket),
                  scanID == scan, focusedNode == requestedFocus else { return }
            let mappingStarted = mappingClock.now
            let serviceDuration = requestStarted.duration(to: mappingStarted)
            let transferDuration = max(.zero, serviceDuration - page.projectionDuration)
            let summary = page.summary
            // The scanner hands the held page back while its scan, revision and
            // arguments are unchanged, and what was made from it alone holds for
            // it.
            let held = heldPresentation.flatMap { $0.page.isSame(as: page) ? $0 : nil }
            // A reused page is the one the last publication showed, and what
            // that publication wrote from it alone is written otherwise only by
            // a new scan or Overview, which drop the held page. Written again,
            // each value would send a change and drop or rebuild what is made
            // from it, so a reused page writes none of them.
            if held == nil { capacitySummary = summary }
            // A write sends a change even of the value held.
            // While a folder is read again the shown state is its rescan's.
            switch folderRescan == nil ? summary.state : .active {
            case .active:
                break
            case .completed:
                if scanState != .complete { scanState = .complete }
            case .stale:
                if !snapshotIsStale { snapshotIsStale = true }
                if scanState == .scanning { scanState = .complete }
            case .cancelling:
                if scanState != .cancelling { scanState = .cancelling }
            case .cancelled:
                if scanState != .cancelled { scanState = .cancelled }
            case let .failed(error):
                let failed = PresentedScanState.failed(Self.describe(error))
                if scanState != failed { scanState = failed }
            }
            let parts = held ?? makePresentation(from: page)
            heldPresentation = parts
            let portableVisualization = parts.visualization
            treemapTypes.updateProjection(portableVisualization)
            let catalog = parts.catalog
            let mappedAt = mappingClock.now

            // Populate the non-published cache before publishing the revision.
            // Main-actor execution is synchronous here, so observers see one
            // coherent hierarchy/list/aggregate projection on their next pass.
            if held == nil {
                listAggregates = parts.aggregates
                aggregateCatalog = catalog
                aggregateExpansion.update(catalog, enabled: true)
                bindAggregateMembers()
                loadAggregateMembers()
                // While the scan runs, shown rows keep their places as their values
                // update and new rows follow them; the final order applies when it
                // ends. A new focus or sort
                // replaces the rows at once, as on Windows.
                let scanRuns = switch summary.state {
                case .active, .cancelling: true
                case .completed, .stale, .cancelled, .failed: false
                }
                if scanRuns, let shown = rankedListOrder, shown.focus == requestedFocus,
                   shown.ascending == requestedAscending {
                    rankedListEntries = Self.keepingShownPlaces(rankedListEntries, in: parts.rankedEntries)
                } else {
                    rankedListEntries = parts.rankedEntries
                }
                rankedListOrder = (requestedFocus, requestedAscending)
                hierarchy = parts.hierarchy
                visualizationItems = parts.items
                visualizationRevision = portableVisualization.revision
                sunburstSegments = parts.segments
                breadcrumbs = parts.breadcrumbs
                listItems = parts.listItems
            } else if aggregateCatalog == nil {
                // A focus change empties the catalog alone: going back to the
                // focus shown reuses its page, whose catalog the expansion still
                // holds, closed, and whose ranked rows keep their places.
                aggregateCatalog = catalog
            }
            // `navigation`'s setter sends a change: write only breadcrumbs the
            // session doesn't hold yet, not each publication's same ones.
            let crumbs = breadcrumbs.map(\.id)
            if navigation.breadcrumbs != crumbs { _ = navigation.updateBreadcrumbs(crumbs, context: navigation.context) }
            if treemapWorkspaceActive {
                treemapTree.synchronize(scan: scan, root: focusedNode,
                    revision: visualizationRevision, selection: selectedNode)
            }
            treemapTypes.synchronize(scan: scan, root: focusedNode, revision: visualizationRevision, complete: resultsState == .complete)
            // A reused page changes nothing the coverage query reads: its lists
            // stay unwritten, the scan and the gathered items are the same, and
            // the Treemap models' changes refresh it themselves. Run again, the
            // query would be cancelled and restarted for nothing.
            if held == nil { refreshGatheredCoverage() }
            requestFileTypeHistogramIfEligible()
            // The completed result is on screen: changes from here on are judged.
            if summary.state == .completed, presentedScan != scan {
                presentedScan = scan
                let service = service
                Task { await service.snapshotDidBecomeVisible(scan) }
            }
            let publishedAt = mappingClock.now
#if DEBUG
            let message = "presentation projection=\(page.projectionDuration) "
                + "transfer=\(transferDuration) "
                + "mapping=\(mappingStarted.duration(to: mappedAt)) "
                + "publication=\(mappedAt.duration(to: publishedAt)) "
                + "items=\(parts.hierarchy.count) list=\(parts.listItems.count) "
                + "reused=\(held != nil)"
            Self.performanceLogger.info("\(message, privacy: .public)")
#endif
        } catch {
            guard !Task.isCancelled, refreshScheduler.accepts(ticket),
                  scanID == scan, focusedNode == requestedFocus else { return }
            if folderRescan == nil, scanState == .scanning {
                finishScanTiming()
                scanState = .failed(Self.describe(error))
            }
        }
    }

    /// What a publication makes from its presentation page alone.
    private func makePresentation(from page: ScanPresentationPage) -> HeldPresentation {
        let portableVisualization = VisualizationProjector.make(from: page.hierarchy)
        // A Smaller Objects group's ID is its catalog display ID, as on GTK
        // and KDE: the scanner's ID is its first member's, so selecting the
        // group would select that member too (D6).
        let catalog = AggregateCatalog(page: page, hierarchyFraction: 0.0001)
        let mappedVisualization = portableVisualization.items.map { Self.present($0, catalog: catalog) }
        // The shared items are made once for the depth policy and the
        // projection, which uses the held lookup.
        let sharedVisualization = mappedVisualization.map(\.sharedTreemapItem)
        let sunburstDepth = DiskitProductCore.SunburstDepthPolicy.maximumDepth(in: sharedVisualization)
        let sunburstVisualization = VisualizationDepthProjection.make(
            items: mappedVisualization,
            shared: sharedVisualization,
            maximumDepth: sunburstDepth,
            originals: &refreshDepthOriginals
        )
        refreshNodesByID.refill(uniqueKeysWithValues: sunburstVisualization.lazy.map { ($0.id, $0.node) })
        func mapListItem(_ item: ListItem) -> PresentedNode {
            // One lookup per item, not one per field.
            let node = refreshNodesByID[item.record.id]
            return PresentedNode(
                id: item.record.id,
                parent: item.record.parent,
                name: item.displayName,
                kind: item.record.kind,
                bytes: item.record.aggregateBytes,
                depth: item.presentationDepth,
                incomplete: Self.isIncomplete(item.record.completeness),
                hasHiddenDescendants: node?.hasHiddenDescendants ?? false,
                hiddenDescendantDepth: node?.hiddenDescendantDepth ?? 0,
                relativeParentPath: item.relativeParentPath
            )
        }
        let mappedListItems = page.listItems.map(mapListItem)
        refreshNodesByID.removeAll(keepingCapacity: true)
        refreshListItemsByID.refill(uniqueKeysWithValues: mappedListItems.lazy.map { ($0.id, $0) })
        let mappedRankedEntries = page.listEntries.compactMap { entry in
            switch entry {
            case let .item(item):
                return refreshListItemsByID[item.record.id].map(PresentedRankedListEntry.item)
            case let .smallObjectAggregate(aggregate):
                return .aggregate(Self.rankedGroupID(aggregate, in: catalog))
            }
        }
        refreshListItemsByID.removeAll(keepingCapacity: true)
        // One pass over the entries, with no interim array of groups.
        let aggregates = page.listEntries.compactMap { entry -> SmallObjectAggregate? in
            guard case let .smallObjectAggregate(aggregate) = entry else { return nil }
            return SmallObjectAggregate(id: Self.rankedGroupID(aggregate, in: catalog), parent: aggregate.parent,
                memberCount: aggregate.memberCount, members: [], bytes: aggregate.bytes)
        }
        return HeldPresentation(page: page, visualization: portableVisualization, catalog: catalog,
            items: mappedVisualization, hierarchy: mappedVisualization.map(\.node),
            listItems: mappedListItems, rankedEntries: mappedRankedEntries,
            segments: SunburstLayout.make(items: sunburstVisualization, originals: &refreshSunburstOriginals),
            breadcrumbs: portableVisualization.breadcrumbs.map(Self.present), aggregates: aggregates,
            fileTypeScope: FileTypeScope(scan: portableVisualization.scan, root: portableVisualization.focusedNode,
                revision: portableVisualization.revision, representedNodes: portableVisualization.items.map(\.id),
                requiresIndex: false))
    }

    private static func rankedGroupID(_ aggregate: SmallObjectAggregateItem, in catalog: AggregateCatalog) -> NodeID {
        catalog.descriptor(id: aggregate.id, parent: aggregate.parent, origin: .ranked)
            .map { NodeID(rawValue: $0.displayID) } ?? aggregate.id
    }

    private func requestFileTypeHistogramIfEligible() {
        // The shown page's scope, held with it.
        guard let scanID, let scope = heldPresentation?.fileTypeScope,
              scope.scan == scanID, scope.root == focusedNode,
              scope.revision == visualizationRevision else { return }
        // `@Published` sends a change for each mutating call, even one that
        // changes nothing, as these mostly don't on a publication. Change a
        // copy and store it only when its version advanced.
        var types = resultsFileTypes
        types.setEnabled(resultsMode == .fileType)
        let generation = types.generation
        types.synchronize(scope, scanState: capacitySummary?.state ?? .active)
        let request = types.takeRequest()
        if types.version != resultsFileTypes.version { resultsFileTypes = types }
        if resultsFileTypes.generation != generation {
            fileTypeTask?.cancel()
            fileTypeTask = nil
            fileTypesByRegion = [:]
        }
        guard let request else { return }
        fileTypeTask = Task { [weak self, service] in
            do {
                let histogram = try await service.fileTypeHistogram(FileTypeQuery(
                    scan: request.scope.scan, root: request.scope.root,
                    representedNodes: request.scope.representedNodes))
                guard let self, !Task.isCancelled else { return }
                guard resultsFileTypes.complete(request, histogram: histogram, index: nil) else { return }
                fileTypesByRegion = Dictionary(uniqueKeysWithValues:
                    (resultsFileTypes.histogram?.regionMappings ?? []).map { ($0.node, Set($0.types)) })
                fileTypeTask = nil
            } catch {
                guard let self, !Task.isCancelled else { return }
                guard resultsFileTypes.fail(request, message: ProductMessage(.file_type_failed_detail,
                    arguments: ["detail": Self.describe(error)])) else { return }
                fileTypeTask = nil
            }
        }
    }

    private func discardFileTypePresentation() {
        fileTypeTask?.cancel()
        fileTypeTask = nil
        resultsFileTypes.reset()
        fileTypesByRegion = [:]
    }

    /// The rows of `incoming`: those in `shown` first, in their shown order,
    /// then the new ones in incoming order. A shown row no longer in
    /// `incoming` (past the page, or now among Smaller Objects) is dropped,
    /// so no row shows a value the scan has replaced.
    private static func keepingShownPlaces(_ shown: [PresentedRankedListEntry],
                                           in incoming: [PresentedRankedListEntry]) -> [PresentedRankedListEntry] {
        enum Key: Hashable { case item(NodeID), aggregate(NodeID) }
        func key(_ entry: PresentedRankedListEntry) -> Key {
            switch entry {
            case let .item(node): .item(node.id)
            case let .aggregate(id): .aggregate(id)
            }
        }
        // No interim array of pairs, and the new rows append to the kept ones
        // rather than to a filtered copy.
        var pending = Dictionary(incoming.lazy.map { (key($0), $0) }, uniquingKeysWith: { first, _ in first })
        var result = shown.compactMap { pending.removeValue(forKey: key($0)) }
        result.reserveCapacity(incoming.count)
        for entry in incoming where pending.removeValue(forKey: key(entry)) != nil { result.append(entry) }
        return result
    }

    private static func present(_ group: SmallObjectAggregate) -> PresentedNode {
        PresentedNode(id: group.id, parent: group.parent,
            name: ProductText.render(ProductMessage(.aggregate_macos_title)), kind: .other,
            bytes: group.bytes, depth: 1, incomplete: false, aggregateMemberCount: group.memberCount)
    }

    private static func present(_ item: ListItem) -> PresentedNode {
        PresentedNode(id: item.record.id, parent: item.record.parent,
            name: item.displayName, kind: item.record.kind, bytes: item.record.aggregateBytes,
            depth: item.presentationDepth, incomplete: isIncomplete(item.record.completeness),
            relativeParentPath: item.relativeParentPath)
    }

    private static func present(_ item: HierarchyItem) -> PresentedNode {
        PresentedNode(
            id: item.record.id,
            parent: item.record.parent,
            name: item.displayName,
            kind: item.record.kind,
            bytes: item.record.aggregateBytes,
            depth: item.depth,
            incomplete: isIncomplete(item.record.completeness)
            , hasHiddenDescendants: item.hasHiddenDescendants,
            hiddenDescendantDepth: item.hiddenDescendantDepth
        )
    }

    private static func present(_ item: VisualizationProjectionItem, catalog: AggregateCatalog) -> VisualizationItem {
        let node: PresentedNode
        var ancestry = item.ancestry
        switch item.source {
        case let .node(hierarchyItem):
            node = present(hierarchyItem)
        case let .smallObjectAggregate(aggregate):
            let id = catalog.descriptor(id: aggregate.id, parent: aggregate.parent, origin: .hierarchy)
                .map { NodeID(rawValue: $0.displayID) } ?? aggregate.id
            // The ancestry ends with the item itself.
            ancestry = Array(ancestry.dropLast()) + [id]
            node = PresentedNode(
                id: id,
                parent: aggregate.parent,
                name: ProductText.render(ProductMessage(.aggregate_macos_title)),
                kind: .other,
                bytes: aggregate.bytes,
                depth: aggregate.depth,
                incomplete: aggregate.incomplete || aggregate.arithmeticOverflow,
                aggregateMemberCount: aggregate.memberCount
            )
        }
        return VisualizationItem(
            node: node,
            branch: item.branchIndex,
            ancestry: ancestry,
            aggregateMemberCount: item.aggregateMemberCount
        )
    }

    private static func isIncomplete(_ completeness: AggregateCompleteness) -> Bool {
        switch completeness {
        case .complete: false
        case .discovering, .incomplete: true
        }
    }

    private static func describe(_ error: any Error) -> String {
        switch error {
        case ScanStartError.authorizationFailure:
            ProductText.render(ProductMessage(.scan_macos_authorization_denied))
        case ScanStartError.unavailableRoot:
            ProductText.render(ProductMessage(.scan_macos_root_unavailable))
        case ScanStartError.unsupportedRootKind:
            ProductText.render(ProductMessage(.scan_macos_unsupported_root))
        default: ProductText.render(ProductMessage(error: error))
        }
    }
}

@MainActor
private final class QuickLookController: NSObject, @preconcurrency QLPreviewPanelDataSource {
    private var item: NSURL?

    func present(_ url: URL) {
        item = url as NSURL
        guard let panel = QLPreviewPanel.shared() else { return }
        panel.dataSource = self
        panel.reloadData()
        panel.makeKeyAndOrderFront(nil)
    }

    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int { item == nil ? 0 : 1 }

    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        item
    }
}

private struct OverviewScanFolderButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .fontWeight(.semibold)
            .foregroundStyle(.white)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(
                configuration.isPressed ? Color.accentColor.opacity(0.76) : Color.accentColor,
                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .stroke(.white.opacity(0.58), lineWidth: 1)
            }
    }
}

/// Escape cancels a running scan from any focused control (D10 decision). The
/// File menu's Cancel shows the key but never received it while the Results
/// list had focus, so the window takes Escape before its
/// controls do. A shown details popup still takes it first; `cancel`, given
/// the window's first responder, returns false when it neither closed a member
/// page, cancelled a scan nor deselected a focused chart's, tree's or Results
/// list's item, leaving the key to the controls.
private struct CancelScanKeyMonitor: NSViewRepresentable {
    let cancel: (NSResponder?) -> Bool

    func makeNSView(context: Context) -> MonitorView {
        let view = MonitorView()
        view.cancel = cancel
        return view
    }
    func updateNSView(_ view: MonitorView, context: Context) { view.cancel = cancel }
    static func dismantleNSView(_ view: MonitorView, coordinator: ()) { view.stop() }

    final class MonitorView: NSView {
        var cancel: (NSResponder?) -> Bool = { _ in false }
        private var monitor: Any?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, event.window === self.window, event.keyCode == 53,
                      event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
                      TreemapDetailSurface.shown?.window == nil,
                      self.cancel(event.window?.firstResponder) else { return event }
                return nil
            }
        }
        func stop() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }
    }
}

/// Space, and Shift+Space, on a focused chart, tree or Results list is Quick
/// Look (M4; Shift+Space is as Space). The File menu's Quick Look
/// holds plain Space, but a focused native list or tree takes a plain
/// character key before any menu shortcut and Shift+Space matches none, so the
/// window, or the Treemap's Results sheet on it (M12), takes the key before
/// its controls do. `quickLook`, given the first responder, returns false to
/// leave the key to it.
private struct QuickLookKeyMonitor: NSViewRepresentable {
    let quickLook: (NSResponder?) -> Bool

    func makeNSView(context: Context) -> MonitorView { MonitorView() }
    func updateNSView(_ view: MonitorView, context: Context) { view.quickLook = quickLook }
    static func dismantleNSView(_ view: MonitorView, coordinator: ()) { view.stop() }

    final class MonitorView: NSView {
        var quickLook: (NSResponder?) -> Bool = { _ in false }
        private var monitor: Any?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, let window = self.window, let source = event.window,
                      source === window || source.sheetParent === window, event.keyCode == 49,
                      event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
                      self.quickLook(source.firstResponder) else { return event }
                return nil
            }
        }
        func stop() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }
    }
}

/// Return, as well as Space, presses a button whose rows say so (the Gather
/// Items toggle, the Sunburst center) while it has keyboard focus. A SwiftUI
/// button takes only Space, and the menu bar's Open Selection and Quick Look
/// take Return and Space before it while an item is selected, so
/// the focused button's mark in its window's `WindowKeyFocus` turns them off.
/// The mark is this button's own, so one losing focus never clears another's.
private struct PressedByReturn: ViewModifier {
    let press: () -> Void
    @Environment(\.windowKeyFocus) private var keyFocus
    @FocusState private var focused: Bool
    @State private var mark = UUID()

    func body(content: Content) -> some View {
        content
            .focused($focused)
            .onChange(of: focused) { _, focused in
                if focused { keyFocus?.focusedReturnButton = mark }
                else if keyFocus?.focusedReturnButton == mark { keyFocus?.focusedReturnButton = nil }
            }
            .onDisappear { if keyFocus?.focusedReturnButton == mark { keyFocus?.focusedReturnButton = nil } }
            .onKeyPress(.return) { press(); return .handled }
    }
}

/// Closing the last window during a Gather run cancels the run, then the
/// window closes. The windows are views of one shared model, and
/// the run belongs to none of them (its folder chooser and prompts are
/// app-modal), so closing one of several leaves the run to the others, which
/// show it and its Cancel.
private struct LastWindowCloseMonitor: NSViewRepresentable {
    let closingLast: () -> Void

    func makeNSView(context: Context) -> MonitorView { MonitorView() }
    func updateNSView(_ view: MonitorView, context: Context) { view.closingLast = closingLast }
    static func dismantleNSView(_ view: MonitorView, coordinator: ()) { view.stop() }

    final class MonitorView: NSView {
        /// The monitors of the open windows.
        static let shown = NSHashTable<MonitorView>.weakObjects()
        var closingLast: () -> Void = {}
        private var observer: NSObjectProtocol?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard let window else { return }
            Self.shown.add(self)
            observer = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification,
                object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.stop()
                    if Self.shown.allObjects.isEmpty { self.closingLast() }
                }
            }
        }
        func stop() {
            if let observer { NotificationCenter.default.removeObserver(observer) }
            observer = nil
            Self.shown.remove(self)
        }
    }
}

/// Grows its window to its content's minimum when that minimum grows past the
/// window's size, keeping the window's top left corner where the screen
/// allows: AppKit holds a window at its minimum only while the user resizes
/// it, so a state that needs more room, such as a Gathered pane or a scan's
/// results in a window restored at an earlier, smaller frame, would otherwise
/// be cut off (M12).
private struct WindowMinimumHolder: NSViewRepresentable {
    let minimum: CGSize

    func makeNSView(context: Context) -> HolderView { HolderView() }
    func updateNSView(_ view: HolderView, context: Context) {
        view.minimum = minimum
        // After this update, once the window has taken the new minimum.
        DispatchQueue.main.async { view.hold() }
    }

    final class HolderView: NSView {
        var minimum = CGSize.zero
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            hold()
        }

        func hold() {
            guard let window, !window.styleMask.contains(.fullScreen) else { return }
            var frame = window.frame
            // The content's minimum, with the window's title bar and toolbar.
            let needed = CGSize(width: ceil(minimum.width + frame.width - window.contentLayoutRect.width),
                                height: ceil(minimum.height + frame.height - window.contentLayoutRect.height))
            guard frame.width < needed.width || frame.height < needed.height else { return }
            let top = frame.maxY
            frame.size = CGSize(width: max(frame.width, needed.width), height: max(frame.height, needed.height))
            frame.origin.y = top - frame.height
            if let visible = window.screen?.visibleFrame {
                frame.origin.x = min(frame.origin.x, max(visible.minX, visible.maxX - frame.width))
                frame.origin.y = max(frame.origin.y, min(visible.minY, visible.maxY - frame.height))
            }
            window.setFrame(frame, display: true)
        }
    }
}

/// The mouse Back and Forward buttons run history Back and Forward, each only
/// when enabled, wherever in the window they are pressed, as browsers
/// do. The charts and the Results list each
/// cancel their own pending Gather click on the same press.
private struct HistoryMouseButtonMonitor: NSViewRepresentable {
    let back: () -> Void
    let forward: () -> Void

    func makeNSView(context: Context) -> MonitorView { MonitorView() }
    func updateNSView(_ view: MonitorView, context: Context) {
        view.back = back
        view.forward = forward
    }
    static func dismantleNSView(_ view: MonitorView, coordinator: ()) { view.stop() }

    final class MonitorView: NSView {
        var back: () -> Void = {}
        var forward: () -> Void = {}
        private var monitor: Any?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .otherMouseDown) { [weak self] event in
                guard let self, event.window === self.window, event.isMouseHistoryButton else { return event }
                if event.buttonNumber == NSEvent.mouseBackButton { self.back() } else { self.forward() }
                return event
            }
        }
        func stop() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }
    }
}

struct RootView: View {
    @ObservedObject var model: ScanViewModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var visualization: VisualizationKind
    @State private var windowMinimum = CGSize.zero
    /// This window's own keyboard focus, which the menu bar reads.
    @StateObject private var keyFocus = WindowKeyFocus()

    init(model: ScanViewModel) {
        self.model = model
        _visualization = State(initialValue: VisualizationLaunchPolicy.initial())
    }

    var body: some View {
        WindowMinimumLayout {
            if model.scanState == nil {
                OverviewView(model: model)
            } else {
                ScanResultView(
                    model: model,
                    visualization: visualization
                )
            }
        }
        .onMinimumSizeChange { windowMinimum = $0 }
        .background(WindowMinimumHolder(minimum: windowMinimum))
        .background(Color(nsColor: .windowBackgroundColor))
        .background(CancelScanKeyMonitor { responder in
            // In a chart or the Results list, an open member page closes
            // before any other Escape meaning (D6).
            if responder is ItemInteractionNSView
                || (responder as? NSTableView).map({ ListMoveKeysMonitor.guards($0) }) == true,
               model.closeMemberPage() { return true }
            if model.canCancel { model.cancel(); return true }
            // With nothing else for it to do, Escape on a focused chart, tree
            // or Results list deselects.
            if responder is TreeActionOutline
                || (responder as? NSTableView).map({ ListMoveKeysMonitor.guards($0) }) == true {
                guard model.selectedNode != nil else { return false }
                model.selectedNode = nil
                return true
            }
            guard let chart = responder as? ItemInteractionNSView, let deselect = chart.deselect,
                  chart.selection() != nil else { return false }
            deselect()
            return true
        })
        .background(QuickLookKeyMonitor { responder in
            guard responder is ItemInteractionNSView || responder is TreeActionOutline
                    || (responder as? NSTableView).map({ ListMoveKeysMonitor.guards($0) }) == true,
                  model.canInspectSelection else { return false }
            model.quickLookSelection()
            return true
        })
        .background(LastWindowCloseMonitor { model.cancelGatheredOperation() })
        // The overview offers no chart choice (D26).
        .focusedSceneValue(\.visualization, model.scanState == nil ? nil : $visualization)
        .focusedSceneObject(keyFocus)
        .environment(\.windowKeyFocus, keyFocus)
        // A folder dropped anywhere on the window scans it (D10 decision).
        .dropDestination(for: URL.self) { urls, _ in
            urls.count == 1 && model.scanDroppedFolder(urls[0])
        }
        .transaction { transaction in
            if reduceMotion { transaction.animation = nil }
        }
        .alert(ProductText.render(ProductMessage(.inspection_unavailable)), isPresented: Binding(
            get: { model.actionError != nil },
            set: { if !$0 { model.dismissActionError() } }
        )) {
            Button(ProductText.render(ProductMessage(.action_ok))) { model.dismissActionError() }
        } message: {
            Text(model.actionError ?? "")
        }
        .alert(ProductText.render(ProductMessage(.status_failed)), isPresented: Binding(
            get: { model.rescanError != nil },
            set: { if !$0 { model.dismissRescanError() } }
        )) {
            Button(ProductText.render(ProductMessage(.action_ok))) { model.dismissRescanError() }
        } message: {
            Text(model.rescanError ?? "")
        }
        .navigationTitle(model.scanState == nil ? ProductText.render(ProductMessage(.window_title)) : model.rootName)
        .toolbar {
            if model.scanState != nil {
                ToolbarItem(placement: .navigation) {
                    Button { model.returnToOverview() } label: {
                        Label(ProductText.render(ProductMessage(.navigation_volumes)), systemImage: "chevron.backward")
                    }
                    .disabled(!model.canReturnToOverview)
                    .help(ProductText.render(ProductMessage(.navigation_macos_volumes_help)))
                    .accessibilityIdentifier("scan.volumes")
                }
            }
            if #available(macOS 26.0, *) {
                ToolbarItem(placement: .primaryAction) {
                    primaryActions
                }
                .sharedBackgroundVisibility(.hidden)
            } else {
                ToolbarItem(placement: .primaryAction) { primaryActions }
            }
        }
    }

    private var primaryActions: some View {
        HStack(spacing: 8) {
            // First, so that nothing beside it moves when a scan ends.
            if model.scanState == .scanning || model.scanState == .cancelling {
                Button(model.scanState == .cancelling ? ProductText.render(ProductMessage(.status_cancelling)) : ProductText.render(ProductMessage(.action_cancel))) {
                    model.cancel()
                }
                .disabled(!model.canCancel)
                .accessibilityIdentifier("scan.cancel")
            }
            if model.scanState == nil {
                scanFolderButton.buttonStyle(OverviewScanFolderButtonStyle())
            } else {
                VisualizationSelector(selection: $visualization)
                scanFolderButton.disabled(!model.canChooseFolder)
            }
        }
    }

    private var scanFolderButton: some View {
        Button { model.chooseFolder() } label: {
            Text(ProductText.render(ProductMessage(.scan_folder_compact)))
        }
        .padding(.trailing, 2)
        .accessibilityIdentifier("overview.scan-folder")
    }
}

private struct VisualizationSelector: View {
    @Binding var selection: VisualizationKind

    var body: some View {
        HStack(spacing: 0) {
            segment(.sunburst)
            segment(.treemap)
        }
        .padding(2)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.88))
        .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .stroke(Color(nsColor: .separatorColor), lineWidth: 1)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("visualization.selector")
    }

    private func segment(_ kind: VisualizationKind) -> some View {
        Button { selection = kind } label: {
            VisualizationGlyph(kind: kind)
                .frame(width: 20, height: 20)
                .frame(width: 28, height: 28)
                .background(
                    selection == kind ? Color.accentColor.opacity(0.34) : .clear,
                    in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(kind == .sunburst ? ProductText.render(ProductMessage(.chart_sunburst)) : ProductText.render(ProductMessage(.chart_treemap)))
        .accessibilityLabel(kind == .sunburst ? ProductText.render(ProductMessage(.chart_sunburst)) : ProductText.render(ProductMessage(.chart_treemap)))
        .accessibilityValue(selection == kind ? ProductText.render(ProductMessage(.selection_selected)) : ProductText.render(ProductMessage(.selection_not_selected)))
        .accessibilityAddTraits(selection == kind ? .isSelected : [])
        .accessibilityIdentifier("visualization.\(kind.rawValue)")
    }
}

private struct VisualizationGlyph: View {
    let kind: VisualizationKind

    var body: some View {
        Canvas { context, size in
            let bounds = CGRect(origin: .zero, size: size).insetBy(dx: 1.5, dy: 1.5)
            let colors: [Color] = [
                Color(nsColor: .systemTeal),
                Color(nsColor: .systemBlue),
                Color(nsColor: .systemPurple),
                Color(nsColor: .systemOrange),
            ]
            switch kind {
            case .sunburst:
                let center = CGPoint(x: bounds.midX, y: bounds.midY)
                let radius = min(bounds.width, bounds.height) / 2
                let innerRadius = radius * 0.34
                let boundaries = [-CGFloat.pi / 2, -0.05, 2.05, CGFloat.pi * 1.5]
                for index in 0..<3 {
                    let gap = CGFloat(0.07)
                    var sector = Path()
                    sector.addArc(
                        center: center,
                        radius: radius,
                        startAngle: .radians(Double(boundaries[index] + gap)),
                        endAngle: .radians(Double(boundaries[index + 1] - gap)),
                        clockwise: false
                    )
                    sector.addArc(
                        center: center,
                        radius: innerRadius,
                        startAngle: .radians(Double(boundaries[index + 1] - gap)),
                        endAngle: .radians(Double(boundaries[index] + gap)),
                        clockwise: true
                    )
                    sector.closeSubpath()
                    context.fill(sector, with: .color(colors[index]))
                }
                context.fill(
                    Path(ellipseIn: CGRect(
                        x: center.x - innerRadius + 0.7,
                        y: center.y - innerRadius + 0.7,
                        width: (innerRadius - 0.7) * 2,
                        height: (innerRadius - 0.7) * 2
                    )),
                    with: .color(colors[3])
                )
            case .treemap:
                let splitX = bounds.minX + bounds.width * 0.58
                let leftY = bounds.minY + bounds.height * 0.55
                let rightY = bounds.minY + bounds.height * 0.38
                let blocks = [
                    CGRect(x: bounds.minX, y: bounds.minY, width: splitX - bounds.minX, height: leftY - bounds.minY),
                    CGRect(x: bounds.minX, y: leftY, width: splitX - bounds.minX, height: bounds.maxY - leftY),
                    CGRect(x: splitX, y: bounds.minY, width: bounds.maxX - splitX, height: rightY - bounds.minY),
                    CGRect(x: splitX, y: rightY, width: bounds.maxX - splitX, height: bounds.maxY - rightY),
                ]
                for (index, block) in blocks.enumerated() {
                    context.fill(
                        Path(block.insetBy(dx: 0.65, dy: 0.65)),
                        with: .color(colors[index])
                    )
                }
            }
        }
        .accessibilityHidden(true)
    }
}

private struct OverviewView: View {
    @ObservedObject var model: ScanViewModel

    var body: some View {
        // The heading, drop target, access help and scan options stay in
        // view; only the volume cards scroll, keeping one row (M12).
        VStack(alignment: .leading, spacing: 20) {
            HStack(spacing: 16) {
                Image("BrandIcon")
                    .resizable()
                    .scaledToFit()
                    .frame(width: 72, height: 72)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 5) {
                    let title = ProductText.render(ProductMessage(.overview_title))
                    let description = ProductText.render(ProductMessage(.overview_description))
                    Text(title)
                        .wrapsBetweenWords(title)
                        .font(.title2.weight(.semibold))
                    Text(description)
                        .foregroundStyle(.secondary)
                        .wrapsBetweenWords(description)
                }
            }
            // Side by side at one height where both fit, else stacked; their
            // own content gives their height.
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: 14) {
                    DropTarget(model: model)
                    AccessCard(model: model)
                }
                .fixedSize(horizontal: false, vertical: true)
                VStack(spacing: 14) {
                    DropTarget(model: model)
                    AccessCard(model: model)
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            if !model.volumeNotice.isEmpty {
                VolumeDiscoveryNotice(lines: model.volumeNotice) { model.reloadVolumes() }
            }
            VolumeCollectionView(volumes: model.volumes, icons: model.volumeIcons) { volume in
                model.scanVolume(volume)
            }
            ScanOptions(model: model)
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("overview.root")
    }
}

/// Why volumes may be missing from the overview, with a way to list them again.
private struct VolumeDiscoveryNotice: View {
    let lines: [String]
    let retry: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(ProductText.render(ProductMessage(.overview_volumes_incomplete)), systemImage: "exclamationmark.triangle")
                .font(.headline)
            ForEach(lines, id: \.self) { line in
                Text(line).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    .wrapsBetweenWords(line)
            }
            let help = ProductText.render(ProductMessage(.overview_volumes_incomplete_help))
            Text(help)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .wrapsBetweenWords(help)
            Button(ProductText.render(ProductMessage(.overview_volumes_retry)), action: retry)
                .accessibilityIdentifier("overview.volumes.retry")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("overview.volumes.notice")
    }
}

/// A text's widest words, laid over one another at their own widths. As a
/// need it keeps a wrapping text at least as wide as its widest word, so it
/// breaks between words, never inside one (M12).
/// simplified: the three longest words by character count stand for the
/// widest; a shorter word of wider glyphs can be wider. Upgrade: measure
/// every word.
struct WidestWords: View {
    let text: String

    var body: some View {
        ZStack {
            ForEach(Array(Self.longest(text).enumerated()), id: \.offset) { Text(verbatim: $0.element).fixedSize() }
        }
    }

    /// The text's words, as the locale's word breaks find them (spaces, or
    /// the dictionary breaks of Chinese and Japanese), longest first.
    static func longest(_ text: String) -> [String] {
        var words: [String] = []
        text.enumerateSubstrings(in: text.startIndex..., options: [.byWords, .localized]) { word, _, _, _ in
            if let word { words.append(word) }
        }
        return Array((words.isEmpty ? [text] : words).sorted { $0.count > $1.count }.prefix(3))
    }
}

// strings-check: not presented (a hidden line in a layout need, never shown)
/// One line of text, for the height it takes in a need.
struct OneLine: View {
    var body: some View { Text(verbatim: " ").fixedSize() }
}
// strings-check: end

/// The content's minimum as the window takes it (M12): its narrowest width,
/// and the height it needs at that width, where its texts wrap to the width
/// they have rather than each to its widest word alone.
private struct WindowMinimumLayout: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Void) -> CGSize {
        guard let content = subviews.first else { return .zero }
        let minimumWidth = content.sizeThatFits(.zero).width
        let width = proposal.width.map { max($0, minimumWidth) }
        let minimumHeight = content.sizeThatFits(ProposedViewSize(width: width ?? minimumWidth, height: 0)).height
        let size = content.sizeThatFits(ProposedViewSize(width: width, height: proposal.height.map { max($0, minimumHeight) }))
        return CGSize(width: max(size.width, minimumWidth), height: max(size.height, minimumHeight))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Void) {
        subviews.first?.place(at: bounds.origin, anchor: .topLeading, proposal: ProposedViewSize(bounds.size))
    }
}

/// Reports the minimum a view's own layout gives it whenever that changes,
/// for a container that does not take its children's minimums, such as a
/// split view: its narrowest width (its size for a zero proposal),
/// and the height it needs at the width it has, where its texts wrap to that
/// width rather than each to its widest word alone.
private struct MinimumSizeReader: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Void) -> CGSize {
        subviews[0].sizeThatFits(proposal)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Void) {
        subviews[0].place(at: bounds.origin, anchor: .topLeading, proposal: ProposedViewSize(bounds.size))
        let narrowest = subviews[0].sizeThatFits(.zero).width
        let height = subviews[0].sizeThatFits(ProposedViewSize(width: max(bounds.width, narrowest), height: 0)).height
        subviews[1].place(at: bounds.origin, anchor: .topLeading,
                          proposal: ProposedViewSize(width: narrowest, height: height))
    }
}

/// Lays out its second subview as proposed, but never smaller than its first
/// subview's minimum (its size for a zero proposal), which it hides.
private struct NeedLayout: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Void) -> CGSize {
        let need = subviews[0].sizeThatFits(.zero)
        // Never measured narrower or shorter than the need: a text proposed
        // less than its widest word would report the height of breaking
        // inside it.
        let own = subviews[1].sizeThatFits(ProposedViewSize(width: proposal.width.map { max($0, need.width) },
                                                            height: proposal.height.map { max($0, need.height) }))
        return CGSize(width: max(need.width, own.width), height: max(need.height, own.height))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Void) {
        subviews[0].place(at: bounds.origin, anchor: .topLeading, proposal: .zero)
        subviews[1].place(at: bounds.origin, anchor: .topLeading, proposal: ProposedViewSize(bounds.size))
    }
}

extension View {
    /// At least the minimum `template` takes: a region with no natural
    /// minimum states its need from its content (M12). A text in
    /// the template keeps its own size only where it is fixed in size.
    func needing<Template: View>(_ template: Template) -> some View {
        NeedLayout {
            template.hidden().accessibilityHidden(true)
            self
        }
    }

    /// A wrapping text, at least as wide as its widest word. Apply its font
    /// after this, so that the words take it too.
    func wrapsBetweenWords(_ text: String) -> some View {
        needing(WidestWords(text: text))
    }

    /// Calls `action` with this view's minimum whenever it changes.
    func onMinimumSizeChange(_ action: @escaping (CGSize) -> Void) -> some View {
        MinimumSizeReader {
            self
            Color.clear
                .allowsHitTesting(false)
                .accessibilityHidden(true)
                .onGeometryChange(for: CGSize.self, of: { $0.size }, action: action)
        }
    }
}

/// The platform's split view metrics, read from AppKit.
@MainActor
enum SplitMetrics {
    /// The thin divider HSplitView, VSplitView and the workspace splits draw.
    static let thinDivider: CGFloat = {
        let split = NSSplitView()
        split.dividerStyle = .thin
        return split.dividerThickness
    }()
}

private struct ResponsiveVolumeGridLayout: Layout {
    let usesAccessibilityTextSize: Bool

    /// The widest card's narrowest width: its texts at their widest word.
    private func narrowestCard(_ subviews: Subviews) -> CGFloat {
        subviews.map { $0.sizeThatFits(.zero).width }.max() ?? 0
    }

    func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout Void
    ) -> CGSize {
        let narrowest = narrowestCard(subviews)
        // Ideally two columns of cards at their own widths; never narrower
        // than one card at its narrowest.
        let ideal = (subviews.map { $0.sizeThatFits(.unspecified).width }.max() ?? 0) * 2
            + VolumeCollectionLayout.spacing
        let availableWidth = max(proposal.width ?? ideal, narrowest)
        let columns = VolumeCollectionLayout.columnCount(
            availableWidth: availableWidth,
            narrowestCard: narrowest,
            usesAccessibilityTextSize: usesAccessibilityTextSize
        )
        let measurements = measurements(for: subviews, width: availableWidth, columns: columns)
        let height = measurements.rowHeights.reduce(0, +)
            + CGFloat(max(measurements.rowHeights.count - 1, 0)) * VolumeCollectionLayout.spacing
        return CGSize(width: availableWidth, height: height)
    }

    func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout Void
    ) {
        let columns = VolumeCollectionLayout.columnCount(
            availableWidth: bounds.width,
            narrowestCard: narrowestCard(subviews),
            usesAccessibilityTextSize: usesAccessibilityTextSize
        )
        let measurements = measurements(for: subviews, width: bounds.width, columns: columns)
        var rowOrigin = bounds.minY
        for (index, subview) in subviews.enumerated() {
            let row = index / columns
            let column = index % columns
            let x = bounds.minX + CGFloat(column) * (measurements.columnWidth + VolumeCollectionLayout.spacing)
            subview.place(
                at: CGPoint(x: x, y: rowOrigin),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: measurements.columnWidth, height: measurements.rowHeights[row])
            )
            if column == columns - 1 || index == subviews.count - 1 {
                rowOrigin += measurements.rowHeights[row] + VolumeCollectionLayout.spacing
            }
        }
    }

    private func measurements(
        for subviews: Subviews,
        width: CGFloat,
        columns: Int
    ) -> (columnWidth: CGFloat, rowHeights: [CGFloat]) {
        let columnWidth = max(
            0,
            (width - CGFloat(columns - 1) * VolumeCollectionLayout.spacing) / CGFloat(columns)
        )
        var rowHeights = Array(
            repeating: CGFloat.zero,
            count: VolumeCollectionLayout.rowCount(volumeCount: subviews.count, columns: columns)
        )
        for (index, subview) in subviews.enumerated() {
            let size = subview.sizeThatFits(ProposedViewSize(width: columnWidth, height: nil))
            rowHeights[index / columns] = max(rowHeights[index / columns], size.height)
        }
        return (columnWidth, rowHeights)
    }
}

struct VolumeCollectionView: View {
    private nonisolated static let gridSpace = "volume.grid"
    let volumes: [VolumeChoice]
    var icons: [String: NSImage] = [:]
    let scan: (VolumeChoice) -> Void
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @FocusState private var focusedVolumeID: String?
    @AccessibilityFocusState private var accessibilityFocusedVolumeID: String?
    /// Each shown card's frame in the grid, for the first row's height.
    @State private var cardFrames: [String: CGRect] = [:]

    /// The first row of cards: the least the cards' scroll area shows.
    private var firstRowHeight: CGFloat {
        guard let top = cardFrames.values.map(\.minY).min() else { return 0 }
        return cardFrames.values.filter { $0.minY - top < 1 }.map(\.height).max() ?? 0
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(ProductText.render(ProductMessage(.overview_volumes)))
                .font(.headline)
            if volumes.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "externaldrive.badge.questionmark")
                        .font(.title)
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    let empty = ProductText.render(ProductMessage(.overview_no_volumes))
                    let help = ProductText.render(ProductMessage(.overview_no_volumes_help))
                    Text(empty)
                        .accessibilityIdentifier("overview.volumes.empty")
                        .wrapsBetweenWords(empty)
                        .font(.headline)
                    Text(help)
                        .foregroundStyle(.secondary)
                        .wrapsBetweenWords(help)
                }
                .padding(14)
                .frame(maxWidth: .infinity)
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
            } else {
                // The cards scroll inside their own area, which shows at
                // least their first row (M12).
                ScrollView {
                    ResponsiveVolumeGridLayout(usesAccessibilityTextSize: dynamicTypeSize.isAccessibilitySize) {
                        ForEach(volumes) { volume in
                            VolumeCard(
                                volume: volume,
                                icon: icons[volume.id],
                                focusedVolumeID: $focusedVolumeID,
                                accessibilityFocusedVolumeID: $accessibilityFocusedVolumeID
                            ) {
                                scan(volume)
                            }
                            .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .named(Self.gridSpace)) }) { frame in
                                cardFrames[volume.id] = frame
                            }
                        }
                    }
                    .coordinateSpace(name: Self.gridSpace)
                }
                .frame(minHeight: firstRowHeight)
                .onChange(of: volumes.map(\.id)) { _, ids in
                    cardFrames = cardFrames.filter { ids.contains($0.key) }
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("overview.volumes")
        .onChange(of: volumes.map(\.id)) { _, _ in
            focusedVolumeID = VolumeCollectionLayout.retainedFocus(focusedVolumeID, in: volumes)
            accessibilityFocusedVolumeID = VolumeCollectionLayout.retainedFocus(
                accessibilityFocusedVolumeID,
                in: volumes
            )
        }
    }
}

private struct VolumeCard: View {
    let volume: VolumeChoice
    /// Read with the volume list; nil until then.
    let icon: NSImage?
    var focusedVolumeID: FocusState<String?>.Binding
    var accessibilityFocusedVolumeID: AccessibilityFocusState<String?>.Binding
    let scan: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                Group {
                    if let icon {
                        Image(nsImage: icon).resizable()
                    } else {
                        Image(systemName: volume.isHome ? "house" : "externaldrive").resizable().scaledToFit()
                    }
                }
                .frame(width: 32, height: 32)
                .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(volume.name)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                        .wrapsBetweenWords(volume.name)
                        .font(.headline)
                    Text(metadata)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .accessibilityIdentifier("volume.path.\(volume.id)")
                        .wrapsBetweenWords(metadata)
                        .font(.caption)
                }
                Spacer(minLength: 8)
                Button(ProductText.render(ProductMessage(.volume_scan)), action: scan)
                    .buttonStyle(.borderedProminent)
                    .fixedSize()
                    .focused(focusedVolumeID, equals: volume.id)
                    .accessibilityFocused(accessibilityFocusedVolumeID, equals: volume.id)
                    .accessibilityIdentifier("volume.scan.\(volume.id)")
                    .onKeyPress(.return) {
                        scan()
                        return .handled
                    }
            }
            if !volume.isHome {
                switch volume.capacityPresentation {
                case let .known(used, free, capacity):
                    VStack(alignment: .leading, spacing: 4) {
                        ProgressView(value: Double(used), total: Double(max(capacity, 1)))
                        Text(ProductText.volumeCapacity(used: ByteText.format(used), free: ByteText.format(free)))
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("volume.capacity.\(volume.id)")
                case .unavailable:
                    Label(ProductText.render(ProductMessage(.volume_capacity_unavailable)), systemImage: "questionmark.circle")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("volume.capacity.\(volume.id)")
                }
            }
        }
        .padding(14)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("volume.card.\(volume.id)")
    }

    private var metadata: String {
        if volume.isHome { return volume.url.path }
        return ProductText.render(ProductMessage(.volume_metadata, arguments: ["format": volume.format], messages: [
            "access": ProductMessage(volume.isReadOnly ? .volume_read_only : .volume_read_write),
            "location": ProductMessage(volume.isLocal ? .volume_local : .volume_provider),
        ]))
    }
}

struct DropTarget: View {
    let model: ScanViewModel

    var body: some View {
        VStack(spacing: 10) {
            let title = ProductText.render(ProductMessage(.overview_drop))
            let help = ProductText.render(ProductMessage(.overview_drop_help))
            Image(systemName: "plus.circle").font(.system(size: 36)).foregroundStyle(.blue)
            Text(title).wrapsBetweenWords(title).font(.headline)
            Text(help).foregroundStyle(.secondary).multilineTextAlignment(.center)
                .wrapsBetweenWords(help).font(.caption)
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
        .dropDestination(for: URL.self) { urls, _ in drop(urls) }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("overview.drop-target")
    }

    /// Takes a drop as the window does (F1.3): one folder scans; a file or
    /// several items do nothing.
    func drop(_ urls: [URL]) -> Bool {
        urls.count == 1 && model.scanDroppedFolder(urls[0])
    }
}

private struct AccessCard: View {
    @ObservedObject var model: ScanViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            let access = ProductText.render(ProductMessage(.overview_access))
            let measured = ProductText.render(ProductMessage(.access_measured_from_results))
            let help = ProductText.render(ProductMessage(.access_macos_metadata_help))
            Label { Text(access).wrapsBetweenWords(access) } icon: { Image(systemName: "hand.raised.fill") }
                .font(.headline)
            Label { Text(measured).wrapsBetweenWords(measured) } icon: { Image(systemName: "shield") }
                .font(.caption).foregroundStyle(.secondary)
            Text(help).foregroundStyle(.secondary).wrapsBetweenWords(help).font(.caption)
            Button(ProductText.render(ProductMessage(.access_macos_settings))) { model.openFullDiskAccessSettings() }
                .buttonStyle(.link)
                .accessibilityIdentifier("overview.full-disk-access")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
    }
}

private struct ScanOptions: View {
    @ObservedObject var model: ScanViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            let title = ProductText.render(ProductMessage(.overview_scan_options))
            let defaults = ProductText.render(ProductMessage(.overview_safe_defaults))
            let follow = ProductText.render(ProductMessage(.scan_follow_links))
            let cross = ProductText.render(ProductMessage(.scan_cross_volumes))
            // Each row wraps where its parts do not fit side by side (M12).
            ViewThatFits(in: .horizontal) {
                HStack {
                    Text(title).font(.headline).fixedSize()
                    Spacer()
                    Text(defaults).font(.caption).foregroundStyle(.secondary).fixedSize()
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).wrapsBetweenWords(title).font(.headline)
                    Text(defaults).foregroundStyle(.secondary).wrapsBetweenWords(defaults).font(.caption)
                }
            }
            let toggles = Group {
                Toggle(isOn: $model.followLinks) { Text(follow).wrapsBetweenWords(follow) }
                    .accessibilityIdentifier("overview.follow-links")
                Toggle(isOn: $model.crossVolumes) { Text(cross).wrapsBetweenWords(cross) }
                    .accessibilityIdentifier("overview.cross-volumes")
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 40) { toggles }.fixedSize()
                VStack(alignment: .leading, spacing: 8) { toggles }
            }
        }
        .padding(18)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
    }
}

/// A window's identity among the Treemap workspace's consumers. An observable
/// object only so that the view holds it as a state object; it publishes
/// nothing.
final class TreemapWorkspaceConsumer: ObservableObject {
    let id = UUID()
}

struct ScanResultView: View {
    @ObservedObject var model: ScanViewModel
    let visualization: VisualizationKind
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.layoutDirection) private var layoutDirection
    @State private var hoveredNode: NodeID?
    @State private var showingAccessDetails = false
    /// This window's place among the shared Treemap workspace's consumers,
    /// a state object so its identity is made once, not at each creation of
    /// the view.
    @StateObject private var treemapConsumer = TreemapWorkspaceConsumer()
    /// This window's latest Gather click, which its charts and tree share;
    /// the model is every window's.
    @StateObject private var latestGatherClick = LatestGatherClick()
    @Environment(\.windowKeyFocus) private var keyFocus
    @AppStorage("treemap.workspace.upperFraction") private var upperFraction = 0.45
    @AppStorage("treemap.workspace.treeFraction") private var treeFraction = 0.70
    @AppStorage("treemap.workspace.gatherFraction") private var gatherFraction = 0.72
    @State private var compactPane = 0
    @State private var showGather = false
    @State private var showResults = false
    /// Gives each Results presentation a new identity.
    @State private var resultsPresentation = 0
    @State private var gatheredAction: GatheredFileAction = .move
    /// Each pane's minimum, as its own layout gives it, for the split views,
    /// which do not take their panes' minimums themselves (M12).
    @State private var needs: [PaneNeed: CGSize] = [:]

    enum PaneNeed: Hashable {
        case chart, list, tree, types, tabs, map, gathered
        /// The Types table's own need, kept here, outside the pane.
        case typesTable
    }

    private func need(_ pane: PaneNeed) -> CGSize { needs[pane] ?? .zero }

    private func measure(_ pane: PaneNeed) -> (CGSize) -> Void {
        { size in if needs[pane] != size { needs[pane] = size } }
    }


    var body: some View {
        VStack(spacing: 0) {
            navigationBar
            Divider()
            statusBar
            Divider()
            if visualization == .treemap {
                treemapWorkspace
            } else {
                // The split holds each pane's own minimum side by side (M12).
                HSplitView {
                    SunburstPanel(model: model, types: model.treemapTypes, layout: model.sunburstSegments, hoveredNode: $hoveredNode)
                        .onMinimumSizeChange(measure(.chart))
                        .frame(minWidth: need(.chart).width)
                    ItemList(model: model, types: model.treemapTypes, segmentStyles: model.sunburstSegmentStyles, hoveredNode: $hoveredNode)
                        .onMinimumSizeChange(measure(.list))
                        .frame(minWidth: need(.list).width)
                }
                .frame(minWidth: need(.chart).width + SplitMetrics.thinDivider + need(.list).width,
                       minHeight: max(need(.chart).height, need(.list).height))
            }
        }
        .environment(\.latestGatherClick, latestGatherClick)
        // Its item belongs to the old scan, whose node IDs a new one reuses,
        // as GTK and KDE clear theirs at a scan start.
        .onChange(of: model.scanTiming?.startedAt) { _, _ in latestGatherClick.node = nil }
        .onAppear { model.updateTreemapWorkspace(visualization == .treemap, consumer: treemapConsumer.id) }
        .onChange(of: visualization) { _, mode in
            model.updateTreemapWorkspace(mode == .treemap, consumer: treemapConsumer.id)
        }
        .onDisappear { model.updateTreemapWorkspace(false, consumer: treemapConsumer.id) }
        .background(HistoryMouseButtonMonitor(back: { model.goBack() }, forward: { model.goForward() }))
        .onChange(of: model.focusedNode) { _, _ in hoveredNode = nil }
        .alert(ProductText.render(ProductMessage(.access_details_title)), isPresented: $showingAccessDetails) {
            Button(ProductText.render(ProductMessage(.access_macos_settings))) {
                model.openFullDiskAccessSettings()
            }
            Button(ProductText.render(ProductMessage(.action_ok)), role: .cancel) {}
        } message: {
            Text(AccessGuidance.message(permissionDeniedCount: model.permissionDeniedCount))
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("scan.result")
    }

    /// The arrows that grow and shrink the tree beside File Types, as key
    /// codes and menu keys. Each moves the divider its own way, so right to
    /// left, where the tree sits on the right, Left grows it.
    private var treeArrows: (grow: (code: UInt16, key: KeyEquivalent), shrink: (code: UInt16, key: KeyEquivalent)) {
        let left = (code: UInt16(123), key: KeyEquivalent.leftArrow)
        let right = (code: UInt16(124), key: KeyEquivalent.rightArrow)
        return layoutDirection == .rightToLeft ? (grow: left, shrink: right) : (grow: right, shrink: left)
    }

    private func resizeWorkspacePane(_ key: UInt16) {
        switch key {
        case 125: upperFraction = min(0.8, upperFraction + 0.05)
        case 126: upperFraction = max(0.2, upperFraction - 0.05)
        case treeArrows.grow.code: treeFraction = min(0.8, treeFraction + 0.05)
        case treeArrows.shrink.code: treeFraction = max(0.2, treeFraction - 0.05)
        default: break
        }
    }

    private var treemapWorkspace: some View {
        let divider = SplitMetrics.thinDivider
        // The upper area's smallest presentation: the tree and the types
        // sharing tabs, each at its own minimum (M12).
        let upperNeed = CGSize(width: max(need(.tree).width, need(.types).width, need(.tabs).width),
                               height: need(.tabs).height + 4 + max(need(.tree).height, need(.types).height))
        let lowerNeed = showGather
            ? CGSize(width: max(need(.map).width, need(.gathered).width),
                     height: need(.map).height + divider + need(.gathered).height)
            : need(.map)
        return VStack(spacing: 0) {
            // One row where the controls fit, else two, else one under another.
            ViewThatFits(in: .horizontal) {
                HStack { workspaceToggles; Spacer(); workspaceResizeMenu }
                VStack(alignment: .leading, spacing: 6) {
                    HStack { workspaceToggles }
                    workspaceResizeMenu
                }
                VStack(alignment: .leading, spacing: 6) {
                    workspaceToggles
                    workspaceResizeMenu
                }
            }.controlSize(.small).padding(8)
            WorkspaceSplit(vertical: false, fraction: $upperFraction,
                           firstMinimum: upperNeed.height, secondMinimum: lowerNeed.height) {
                GeometryReader { geometry in
                    // Tabs wherever the tree and the types do not both fit
                    // side by side at their own minimum widths (M12).
                    if geometry.size.width < need(.tree).width + divider + need(.types).width {
                        VStack(spacing: 4) {
                            workspaceTabs
                                .onMinimumSizeChange(measure(.tabs))
                            if compactPane == 0 { treePane.onMinimumSizeChange(measure(.tree)) }
                            else { typesPane.onMinimumSizeChange(measure(.types)) }
                        }
                    } else {
                        WorkspaceSplit(vertical: true, fraction: $treeFraction,
                                       firstMinimum: need(.tree).width, secondMinimum: need(.types).width) {
                            treePane.onMinimumSizeChange(measure(.tree))
                        } second: {
                            typesPane.onMinimumSizeChange(measure(.types))
                        }
                        // The tabs' need, for the window's minimum.
                        .background { workspaceTabs.hidden().accessibilityHidden(true).onMinimumSizeChange(measure(.tabs)) }
                    }
                }
            } second: {
                if showGather {
                    WorkspaceSplit(vertical: false, fraction: $gatherFraction,
                                   firstMinimum: need(.map).height, secondMinimum: need(.gathered).height) {
                        mapPane.onMinimumSizeChange(measure(.map))
                    } second: {
                        GatheredFilesPane(model: model, selectedAction: $gatheredAction)
                            .onMinimumSizeChange(measure(.gathered))
                    }
                } else { mapPane.onMinimumSizeChange(measure(.map)) }
            }
            .frame(minWidth: max(upperNeed.width, lowerNeed.width),
                   minHeight: upperNeed.height + divider + lowerNeed.height)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("treemap.workspace")
        // As in Results, the retained Gather action stays readable while the pane is hidden.
        .accessibilityCustomContent(Text(ProductText.render(ProductMessage(.gathered_action_accessible))),
            Text(gatheredAction.label))
        .background(WorkspaceResizeKeys(command: resizeWorkspacePane))
        .onChange(of: model.gatheredFiles.count) { old, new in
            if old == 0 && new > 0 { showGather = true }
            if new == 0 { showGather = false }
        }
        // A member page opened from the map shows in Results, as GTK shows
        // Results for one (M12).
        .onChange(of: model.memberPageGroup) { _, group in
            if group != nil { showResults = true }
        }
        // A reopened sheet kept views removed while it was closed in its
        // accessibility tree, so each presentation builds
        // fresh content. Selection, sort and expansion live in the model; the
        // sheet's own Gather action starts again at its default.
        .sheet(isPresented: $showResults, onDismiss: { resultsPresentation += 1 }) {
            // The sheet takes the list's own needs (M12).
            VStack {
                HStack { Spacer(); Button(ProductText.render(ProductMessage(.action_done))) { showResults = false }.fixedSize() }.padding(8)
                ItemList(model: model, types: model.treemapTypes, segmentStyles: [:], hoveredNode: $hoveredNode)
            }.id(resultsPresentation)
            // The sheet's lists and toggle record their focus in the window's
            // `WindowKeyFocus`. Published here as well as by RootView, the
            // same object reaches the menu bar while the sheet is key, whether
            // or not SwiftUI gives a key sheet its window's scene objects
            // (not observed either way).
            .focusedSceneObject(keyFocus)
        }
    }

    @ViewBuilder
    private var workspaceToggles: some View {
        Toggle(ProductText.render(ProductMessage(.gathered_mode)), isOn: $model.gatherModeEnabled).toggleStyle(.button)
            .disabled(!model.canToggleGatherMode)
            .modifier(PressedByReturn { model.gatherModeEnabled.toggle() })
            .help(ProductText.render(ProductMessage(.gathered_macos_mode_help)))
            .accessibilityIdentifier("gather.mode")
            .fixedSize()
        Toggle(ProductText.render(ProductMessage(.gathered_title)), isOn: $showGather).toggleStyle(.button)
            .accessibilityIdentifier("workspace.gather")
            .fixedSize()
        Toggle(ProductText.render(ProductMessage(.results_title)), isOn: $showResults).toggleStyle(.button)
            .accessibilityIdentifier("workspace.results")
            .fixedSize()
    }

    private var workspaceResizeMenu: some View {
        Menu {
            Button(workspaceText("workspace.upper.increase")) { resizeWorkspacePane(125) }
                .keyboardShortcut(.downArrow, modifiers: [.control, .option])
            Button(workspaceText("workspace.upper.decrease")) { resizeWorkspacePane(126) }
                .keyboardShortcut(.upArrow, modifiers: [.control, .option])
            // The arrows the keys take, as chosen for the text direction:
            // SwiftUI's automatic localization would mirror them again.
            Button(workspaceText("workspace.tree.increase")) { resizeWorkspacePane(treeArrows.grow.code) }
                .keyboardShortcut(treeArrows.grow.key, modifiers: [.control, .option], localization: .withoutMirroring)
            Button(workspaceText("workspace.tree.decrease")) { resizeWorkspacePane(treeArrows.shrink.code) }
                .keyboardShortcut(treeArrows.shrink.key, modifiers: [.control, .option], localization: .withoutMirroring)
            Button(workspaceText("workspace.gather.increase")) { gatherFraction = max(0.2, gatherFraction - 0.05) }
            Button(workspaceText("workspace.gather.decrease")) { gatherFraction = min(0.8, gatherFraction + 0.05) }
        } label: { Label(workspaceText("workspace.resize"), systemImage: "rectangle.split.2x2") }
        .fixedSize()
        .accessibilityIdentifier("workspace.resize")
    }

    private var workspaceTabs: some View {
        Picker(workspaceText("workspace.pane"), selection: $compactPane) {
            Text(workspaceText("tree.title")).tag(0)
            Text(ProductText.render(ProductMessage(.workspace_types_title))).tag(1)
        }.pickerStyle(.segmented).fixedSize().padding(.horizontal, 10)
    }

    /// The Types pane is made again each time it moves between the split and
    /// the tabs, and whether it shares the tabs follows from its minimum. Its
    /// table's need is kept here, so the pane made again states it from the
    /// start. A table that began with none gave the pane, newly in the tabs, a
    /// minimum narrow enough to sit beside the tree, so it moved back into the
    /// split, where its table, once read, ran past the slot it was given.
    private var typesPane: some View {
        TreemapTypesPane(model: model.treemapTypes, metric: model.metricLabel, retry: model.retryTreemapTypes,
                         tableNeed: Binding(get: { need(.typesTable) }, set: { needs[.typesTable] = $0 }))
    }

    private var treePane: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(workspaceText("tree.title")).font(.headline).fixedSize()
                Spacer()
            }.padding(.horizontal, 10)
            TreemapTreeNotice(tree: model.treemapTree, retry: model.retryTreemapTree)
            TreemapTree(tree: model.treemapTree, selection: model.selectedNode, metricLabel: model.metricLabel, rootPath: model.scanDisplayPath,
                select: model.selectTreeNode, deselect: { model.selectedNode = nil }, open: model.openView,
                quickLook: model.quickLook, reveal: model.reveal, openInApplication: model.openInApplication,
                gather: { model.bindGather(at: $0) },
                canGather: model.canGather, isGathered: model.isGathered,
                isInGatheredSubtree: model.isInGatheredSubtree, gatherModeEnabled: model.gatherModeEnabled)
        }
    }

    private var mapPane: some View {
        TreemapPanel(model: model, tree: model.treemapTree, types: model.treemapTypes, hoveredNode: $hoveredNode)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("workspace.map")
    }

    private var navigationBar: some View {
        // One search for the selection per body, for both buttons.
        let canInspect = model.canInspectSelection
        return HStack(spacing: 8) {
            Button { model.goBack() } label: { Image(systemName: "chevron.left") }
                .disabled(!model.canGoBack)
                .help(ProductText.render(ProductMessage(.navigation_macos_back_help)))
                .accessibilityLabel(ProductText.render(ProductMessage(.navigation_back)))
                .accessibilityIdentifier("scan.back")
            Button { model.goForward() } label: { Image(systemName: "chevron.right") }
                .disabled(!model.canGoForward)
                .help(ProductText.render(ProductMessage(.navigation_macos_forward_help)))
                .accessibilityLabel(ProductText.render(ProductMessage(.navigation_forward)))
                .accessibilityIdentifier("scan.forward")
            Divider().frame(height: 18)
            ForEach(model.breadcrumbs) { crumb in
                Button(crumb.name) { model.navigate(to: crumb.id) }
                    .buttonStyle(.plain)
                    .disabled(crumb.id == model.focusedNode)
                    .lineLimit(1)
                    .accessibilityIdentifier("scan.breadcrumb.\(crumb.id.rawValue)")
                if crumb.id != model.breadcrumbs.last?.id {
                    Image(systemName: "chevron.right")
                        .font(.caption2).foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                }
            }
            Spacer()
            Button { model.quickLookSelection() } label: { Label(ProductText.render(ProductMessage(.inspection_quick_look)), systemImage: "eye") }
                .disabled(!canInspect)
                .accessibilityIdentifier("scan.quick-look")
            Button { model.revealSelection() } label: { Label(ProductText.render(ProductMessage(.inspection_reveal)), systemImage: "folder") }
                .disabled(!canInspect)
                .accessibilityIdentifier("scan.reveal")
            if model.canRescan {
                Button(ProductText.render(ProductMessage(.rescan_label))) { model.rescan() }
                    .accessibilityIdentifier("scan.rescan")
            }
        }
        .controlSize(.small)
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("scan.navigation")
    }

    private var statusBar: some View {
        // The capacity presentation and the error codes, computed once per
        // body rather than at each read.
        let capacity = model.capacityPresentation
        let allocationExceedsUsed = capacity?.allocationExceedsUsed == true
        return HStack(spacing: 10) {
            if let state = model.scanState {
                if state == .scanning || state == .cancelling {
                    ScanActivityIndicator(
                        state: state,
                        reduceMotion: reduceMotion,
                        color: statusColor(state)
                    )
                    .accessibilityIdentifier("scan.status")
                } else {
                    Label(statusLabel(state), systemImage: statusSymbol(state))
                        .foregroundStyle(statusColor(state))
                        .accessibilityIdentifier("scan.status")
                }
                if model.snapshotIsStale {
                    Label(model.staleStatusText, systemImage: "clock.badge.exclamationmark")
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .foregroundStyle(.orange)
                        .help(model.staleStatusHelp)
                        .accessibilityHint(model.staleStatusHelp)
                        .accessibilityIdentifier("scan.stale-status")
                }
                if model.liveVisualizationPaused {
                    Label(ProductText.render(ProductMessage(.status_live_paused)), systemImage: "pause.circle")
                        .foregroundStyle(.orange)
                        .help(ProductText.render(ProductMessage(.status_live_paused_help)))
                        .accessibilityIdentifier("scan.live-view-paused")
                }
                if allocationExceedsUsed {
                    Label(ProductText.render(ProductMessage(.capacity_overlap_title)), systemImage: "square.on.square")
                        .foregroundStyle(.orange)
                        .help(ProductText.render(ProductMessage(.capacity_overlap_explanation)))
                        .accessibilityIdentifier("scan.shared-storage-overlap")
                }
                if case let .failed(message) = state {
                    Text(message).foregroundStyle(.secondary)
                } else {
                    if model.metric == .providerReportedBytes {
                        Label(ProductText.render(ProductMessage(.status_reported_found, arguments: ["size": ByteText.format(model.progress.knownBytes)])),
                              systemImage: "icloud")
                            .foregroundStyle(.secondary)
                            .help(ProductText.render(ProductMessage(.metric_reported_help)))
                    } else {
                        if allocationExceedsUsed, let capacity {
                            Text(ProductText.render(ProductMessage(.status_allocation_volume, arguments: [
                                "size": ByteText.format(model.progress.knownBytes),
                                "used": ByteText.format(capacity.usedBytes)])))
                                .foregroundStyle(.secondary)
                        } else {
                            Text(ProductText.render(ProductMessage(.status_allocated_found, arguments: ["size": ByteText.format(model.progress.knownBytes)])))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            Spacer()
            Text(AppText.itemCount(model.progress.discoveredNodes))
            if model.progress.issueCount > 0 {
                Menu {
                    ForEach(model.progress.issueCounts, id: \.category) { issue in
                        Text(AppText.issueCategoryCount(issue.category.displayName, count: issue.count))
                    }
                    let recoverableIOCodes = model.recoverableIOCodes
                    if !recoverableIOCodes.isEmpty {
                        Divider()
                        ForEach(recoverableIOCodes, id: \.self) { code in
                            Text(AppText.errnoDetail(code: code, detail: String(cString: strerror(code))))
                        }
                    }
                    if model.permissionDeniedCount > 0 {
                        Divider()
                        Text(ProductText.render(ProductMessage(.status_permission_counts_help)))
                    }
                } label: {
                    Label(AppText.issueCount(model.progress.issueCount), systemImage: "exclamationmark.triangle")
                }
                .menuStyle(.borderlessButton)
                .help(model.progress.issueCounts.lazy.map {
                    AppText.issueCategoryCount($0.category.displayName, count: $0.count)
                }.joined(separator: "\n"))
                if model.permissionDeniedCount > 0 {
                    Button(ProductText.render(ProductMessage(.access_details_action))) { showingAccessDetails = true }
                        .buttonStyle(.link)
                }
            }
        }
        // The status texts elide in one row (M12).
        .lineLimit(1)
        .font(.caption)
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
    }

    private func statusColor(_ state: PresentedScanState) -> Color {
        switch state {
        case .complete: model.progress.issueCount > 0 || model.snapshotIsStale ? .orange : .green
        case .failed: .red
        case .cancelling, .cancelled: .orange
        case .scanning: .blue
        }
    }

    private func statusLabel(_ state: PresentedScanState) -> String {
        guard state == .complete else { return state.label }
        return model.progress.issueCount > 0
            ? ProductText.render(ProductMessage(.status_partial_result))
            : ProductText.render(ProductMessage(.bridge_complete))
    }

    private func statusSymbol(_ state: PresentedScanState) -> String {
        guard state == .complete else { return state.symbol }
        return model.progress.issueCount > 0 ? "exclamationmark.triangle.fill" : state.symbol
    }
}

enum AccessGuidance {
    static func message(permissionDeniedCount: UInt64, locale: Locale = .current) -> String {
        ProductText.render(
            ProductMessage(.access_macos_denied_guidance, count: permissionDeniedCount),
            locale: locale
        )
    }
}

enum AppText {
    static func isolatedFilesystemText(_ text: String) -> String {
        "\u{2068}\(text)\u{2069}"
    }

    static func itemCount(_ count: UInt64, locale: Locale = .current) -> String {
        ProductText.render(ProductMessage(.items_count, count: count), locale: locale)
    }

    static func itemCount(_ count: Int, locale: Locale = .current) -> String {
        itemCount(UInt64(clamping: count), locale: locale)
    }

    static func issueCount(_ count: UInt64, locale: Locale = .current) -> String {
        ProductText.render(ProductMessage(.issues_count, count: count), locale: locale)
    }

    static func issueCategoryCount(
        _ category: String,
        count: UInt64,
        locale: Locale = .current
    ) -> String {
        let count = Int64(clamping: count)
        return ProductText.render(ProductMessage(.issues_macos_category_count, arguments: [
            "category": category, "count": count.formatted(.number.locale(locale))
        ]), locale: locale)
    }

    static func errnoDetail(code: Int32, detail: String, locale: Locale = .current) -> String {
        ProductText.render(ProductMessage(.issues_errno_detail, arguments: [
            "code": code.formatted(.number.locale(locale)), "detail": detail
        ]), locale: locale)
    }

    static func smallerObjectsAccessibilityLabel(
        count: Int,
        bytes: String? = nil,
        locale: Locale = .current
    ) -> String {
        ProductText.render(ProductMessage(
            bytes == nil ? .aggregate_macos_accessibility : .aggregate_macos_size_accessibility,
            arguments: bytes.map { ["bytes": $0] } ?? [:],
            count: UInt64(clamping: count)
        ), locale: locale)
    }

    static func capacityAccessibilityValue(
        accounted: String,
        unfinished: String,
        unaccounted: String,
        free: String,
        locale: Locale = .current
    ) -> String {
        ProductText.render(ProductMessage(.capacity_accessible_description, arguments: [
            "accounted": accounted, "unfinished": unfinished,
            "unaccounted": unaccounted, "free": free
        ]), locale: locale)
    }

    static func gatheredProgress(completed: Int, total: Int, locale: Locale = .current) -> String {
        ProductText.render(ProductMessage(.gathered_processing, arguments: [
            "completed": completed.formatted(.number.locale(locale)),
            "total": total.formatted(.number.locale(locale))
        ]), locale: locale)
    }

    static func sortSummary(metric: String, ascending: Bool, locale: Locale = .current) -> String {
        ProductText.render(ProductMessage(.table_sort_summary, arguments: ["metric": metric], messages: [
            "direction": ProductMessage(ascending ? .sort_ascending : .sort_descending)
        ]), locale: locale)
    }

    static func depth(_ depth: Int, locale: Locale = .current) -> String {
        ProductText.render(ProductMessage(.chart_depth, arguments: [
            "depth": Int64(clamping: depth).formatted(.number.locale(locale))
        ]), locale: locale)
    }

    static func smallerItems(in folderName: String, locale: Locale = .current) -> String {
        ProductText.render(ProductMessage(.chart_smaller_items_in, arguments: [
            "name": folderName
        ]), locale: locale)
    }

    static func itemAccessibilityLabel(name: String, bytes: String, locale: Locale = .current) -> String {
        ProductText.render(ProductMessage(.chart_item_accessibility, arguments: [
            "name": name, "bytes": bytes
        ]), locale: locale)
    }

    static func chartCenterAccessibilityLabel(
        name: String,
        bytes: String,
        canGoToParent: Bool,
        locale: Locale = .current
    ) -> String {
        ProductText.render(ProductMessage(
            canGoToParent ? .chart_center_parent_accessibility : .chart_center_root_accessibility,
            arguments: ["name": name, "bytes": bytes]
        ), locale: locale)
    }

    static func segmentAccessibilityValue(
        bytes: String,
        depth: Int,
        incomplete: Bool,
        hiddenLevels: Int,
        locale: Locale = .current
    ) -> String {
        let key: ProductMessageKey
        switch (incomplete, hiddenLevels > 0) {
        case (true, true): key = .chart_segment_incomplete_hidden_accessibility
        case (true, false): key = .chart_segment_incomplete_accessibility
        case (false, true): key = .chart_segment_hidden_accessibility
        case (false, false): key = .chart_segment_accessibility
        }
        return ProductText.render(ProductMessage(key, arguments: [
            "bytes": bytes,
            "depth": Int64(clamping: depth).formatted(.number.locale(locale))
        ], count: hiddenLevels > 0 ? UInt64(clamping: hiddenLevels) : nil), locale: locale)
    }
}

private struct ScanActivityIndicator: View {
    let state: PresentedScanState
    let reduceMotion: Bool
    let color: Color

    var body: some View {
        HStack(spacing: 6) {
            if reduceMotion {
                Image(systemName: state == .cancelling
                      ? "stop.circle.fill"
                      : "ellipsis.circle.fill")
            } else {
                ProgressView()
                    .controlSize(.small)
                    .tint(color)
                    .accessibilityHidden(true)
            }
            Text(state.label)
        }
        .foregroundStyle(color)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(state.label)
        .accessibilityValue(state == .cancelling
                            ? ProductText.render(ProductMessage(.status_cancellation_progress))
                            : ProductText.render(ProductMessage(.status_scan_progress)))
    }
}

private extension ScanIssueCategory {
    var displayName: String {
        switch self {
        case .permissionDenied:
            ProductText.render(ProductMessage(.issue_permission_denied))
        case .vanishedOrReplaced:
            ProductText.render(ProductMessage(.issue_changed))
        case .unsupportedMetadata:
            ProductText.render(ProductMessage(.issue_metadata))
        case .mountBoundary:
            ProductText.render(ProductMessage(.issue_mount_boundary))
        case .externalSymbolicLink:
            ProductText.render(ProductMessage(.issue_external_link))
        case .cycleOrReference:
            ProductText.render(ProductMessage(.issue_repeated_reference))
        case .providerSizeOmitted:
            ProductText.render(ProductMessage(.issue_provider_size))
        case .materializationRequired:
            ProductText.render(ProductMessage(.issue_not_materialized))
        case .arithmeticOverflow:
            ProductText.render(ProductMessage(.issue_size_overflow))
        case .unexpectedTraversalFailure:
            ProductText.render(ProductMessage(.issue_traversal))
        case .recoverableIO:
            ProductText.render(ProductMessage(.issue_filesystem_operation))
        case .connectionLost:
            ProductText.render(ProductMessage(.issue_connection_lost))
        }
    }
}

/// The latest pointer Gather click's item in one window, which every chart
/// and the tree there read and set, so it never joins a later Gather click in
/// either view, as on the other clients; a plain chart click and a new scan
/// clear it. Not published: no view draws it.
@MainActor
final class LatestGatherClick: ObservableObject {
    var node: NodeID?
}

private struct LatestGatherClickKey: EnvironmentKey {
    static let defaultValue: LatestGatherClick? = nil
}

extension EnvironmentValues {
    /// The window's latest Gather click; nil outside a scan result view,
    /// where each chart and tree keeps its own.
    var latestGatherClick: LatestGatherClick? {
        get { self[LatestGatherClickKey.self] }
        set { self[LatestGatherClickKey.self] = newValue }
    }
}

struct ItemInteractionOverlay: NSViewRepresentable {
    let resolve: (CGPoint) -> NodeID?
    let select: (NodeID) -> Void
    let activate: (NodeID) -> Void
    /// Binds a toggle without selecting to the collection as it is now: a
    /// Gather click has already selected the item (D1 decision), and opening
    /// its menu did too. A Gather click binds at the click and runs the
    /// toggle after the double-click interval (`bindGather`).
    let gather: (NodeID) -> () -> Bool
    let canGather: (NodeID) -> Bool
    let isGathered: (NodeID) -> Bool
    let gatherModeEnabled: Bool
    let quickLook: (NodeID) -> Void
    let canOpenView: (NodeID) -> Bool
    let openView: (NodeID) -> Void
    let reveal: (NodeID) -> Void
    let openInApplication: (NodeID) -> Void
    /// Gathered, or inside a gathered folder: the Gather entry's label (D4 decision).
    var isInGatheredSubtree: (NodeID) -> Bool = { _ in false }
    var canInspect: (NodeID) -> Bool = { _ in true }
    /// A file-type group's menu entry (D7 decision); nil for other nodes.
    var groupMenu: (NodeID) -> (closes: Bool, enabled: Bool)? = { _ in nil }
    var openGroup: (NodeID) -> Void = { _ in }
    /// A Smaller Objects group's menu entry (D6); nil for other nodes.
    var smallerObjectsMenu: (NodeID) -> (collapses: Bool, enabled: Bool)? = { _ in nil }
    var toggleMemberPage: (NodeID) -> Void = { _ in }
    /// Closes an open member page while the chart has focus, before a shown
    /// details popup closes (D6); false when none is open.
    var escape: () -> Bool = { false }
    /// The Sunburst's and the map's: a plain repeat click on the
    /// selected item, and Escape with nothing else to do, deselect through it,
    /// and a Gather click that adds an item takes the selection with it. Nil
    /// elsewhere, where a repeat click keeps the selection (D2 decision) and
    /// a Gather click toggles its item alone.
    var deselect: (() -> Void)? = nil
    var inputEnabled = true
    var handlesContextMenu = true
    var diagnosticContext = "item"
    var detailContext: String? = nil
    var detailTargets: [NodeID] = []
    var detailText: (NodeID) async -> String? = { _ in nil }
    var detailRect: (NodeID) -> CGRect? = { _ in nil }
    /// A scroll over the chart, which closes a shown hover callout (D14 decision).
    var scrolled: () -> Void = {}
    /// The Sunburst's keyboard stops in presented order; nil takes no keyboard
    /// focus unless `detailContext` gives the map's (D11 decision).
    var keyTargets: [NodeID]? = nil
    /// The selected item, where the chart keys start (D11 decision).
    var selection: () -> NodeID? = { nil }

    func makeNSView(context: Context) -> ItemInteractionNSView {
        ItemInteractionNSView(
            resolve: resolve,
            select: select,
            activate: activate,
            gather: gather,
            canGather: canGather,
            isGathered: isGathered,
            gatherModeEnabled: gatherModeEnabled,
            quickLook: quickLook,
            canOpenView: canOpenView,
            openView: openView,
            reveal: reveal,
            openInApplication: openInApplication,
            handlesContextMenu: handlesContextMenu,
            diagnosticContext: diagnosticContext,
            canInspect: canInspect, groupMenu: groupMenu, openGroup: openGroup,
            isInGatheredSubtree: isInGatheredSubtree
        )
    }

    func updateNSView(_ view: ItemInteractionNSView, context: Context) {
        if let shared = context.environment.latestGatherClick { view.latestGatherClick = shared }
        view.inputEnabled = inputEnabled
        if let detailContext {
            if view.chartDetails == nil { view.chartDetails = TreemapChartDetails(view: view) }
            view.chartDetails?.context = detailContext
            view.chartDetails?.targets = detailTargets
            view.chartDetails?.text = detailText
            view.chartDetails?.rect = detailRect
        } else { view.chartDetails?.dismantle(); view.chartDetails = nil }
        view.resolve = resolve
        view.canInspect = canInspect
        view.groupMenu = groupMenu
        view.openGroup = openGroup
        view.smallerObjectsMenu = smallerObjectsMenu
        view.toggleMemberPage = toggleMemberPage
        view.escape = escape
        view.deselect = deselect
        view.select = select
        view.activate = activate
        view.gather = gather
        view.canGather = canGather
        view.isGathered = isGathered
        view.isInGatheredSubtree = isInGatheredSubtree
        view.gatherModeEnabled = gatherModeEnabled
        view.quickLook = quickLook
        view.canOpenView = canOpenView
        view.openView = openView
        view.reveal = reveal
        view.openInApplication = openInApplication
        view.handlesContextMenu = handlesContextMenu
        view.diagnosticContext = diagnosticContext
        view.scrolled = scrolled
        view.keyTargets = keyTargets
        view.selection = selection
    }

    static func dismantleNSView(
        _ view: ItemInteractionNSView,
        coordinator: ()
    ) {
        view.dismantle()
    }
}

/// Every item menu's Gather entry takes one catalog label by state (D4
/// decision): Remove for a gathered item, Included inside a gathered folder,
/// otherwise Gather. Each menu enables it only for a gatherable item.
enum GatherMenuEntry {
    static func title(gathered: Bool, inGatheredSubtree: Bool) -> String {
        ProductText.render(ProductMessage(gathered ? .gathered_remove
            : inGatheredSubtree ? .gathered_included : .gathered_add))
    }
}

final class ItemInteractionNSView: NSView {
    var canInspect: (NodeID) -> Bool
    var groupMenu: (NodeID) -> (closes: Bool, enabled: Bool)?
    var openGroup: (NodeID) -> Void
    var smallerObjectsMenu: (NodeID) -> (collapses: Bool, enabled: Bool)? = { _ in nil }
    var toggleMemberPage: (NodeID) -> Void = { _ in }
    var escape: () -> Bool = { false }
    /// See `ItemInteractionOverlay.deselect`.
    var deselect: (() -> Void)?
    var resolve: (CGPoint) -> NodeID?
    var select: (NodeID) -> Void
    var activate: (NodeID) -> Void
    var gather: (NodeID) -> () -> Bool
    var canGather: (NodeID) -> Bool
    var isGathered: (NodeID) -> Bool
    var isInGatheredSubtree: (NodeID) -> Bool
    var gatherModeEnabled: Bool
    var quickLook: (NodeID) -> Void
    var canOpenView: (NodeID) -> Bool
    var openView: (NodeID) -> Void
    var reveal: (NodeID) -> Void
    var openInApplication: (NodeID) -> Void
    var handlesContextMenu: Bool
    var diagnosticContext: String
    var scrolled: () -> Void = {}
    /// The Sunburst's keyboard stops; the map's are its details' targets (D11 decision).
    var keyTargets: [NodeID]?
    var selection: () -> NodeID? = { nil }
    var inputEnabled = true {
        didSet {
            guard oldValue != inputEnabled, !inputEnabled else { return }
            chartDetails?.dismiss()
            pendingGather?.cancel(); pendingGather = nil
            lastClickNode = nil; lastClickTimestamp = nil; contextNode = nil
        }
    }
    var chartDetails: TreemapChartDetails?
    override var acceptsFirstResponder: Bool { chartDetails != nil || keyTargets != nil }
    /// The Sunburst shows focus with the system ring around its circle; the
    /// map marks its current item instead.
    override var focusRingMaskBounds: NSRect { chartDetails == nil ? bounds : .zero }
    override func drawFocusRingMask() {
        if chartDetails == nil { NSBezierPath(ovalIn: bounds).fill() }
    }
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let rect = chartDetails?.focusRect else { return }
        NSColor.keyboardFocusIndicatorColor.setStroke()
        let path = NSBezierPath(rect: rect.insetBy(dx: 2, dy: 2))
        path.lineWidth = 2
        path.setLineDash([4, 3], count: 2, phase: 0)
        path.stroke()
    }
    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted, inputEnabled, let details = chartDetails, let first = details.targets.first {
            details.show(details.current ?? first, keyboard: true)
        }
        return accepted
    }
    override func keyDown(with event: NSEvent) {
        guard inputEnabled else { return }
        if let chartDetails {
            if chartDetails.key(event) { return }
        } else if let id = ChartMoveKeys.target(for: event, from: selection(), in: keyTargets ?? []) {
            // The Sunburst's arrows, Home and End move and select (D11 decision).
            select(id)
            return
        }
        super.keyDown(with: event)
    }
    override func setFrameSize(_ newSize: NSSize) {
        if newSize != frame.size { chartDetails?.dismiss() }
        super.setFrameSize(newSize)
    }
    override func resignFirstResponder() -> Bool {
        Task { @MainActor [weak self] in
            guard let self, window?.firstResponder !== self else { return }
            if let popup = chartDetails?.popup, let responder = window?.firstResponder as? NSView,
               responder === popup || responder.isDescendant(of: popup) { return }
            chartDetails?.dismiss()
        }
        return super.resignFirstResponder()
    }
    private var contextNode: NodeID?
    /// The Gather click pending on contextNode when its item menu opened.
    private var contextGatherClick: DispatchWorkItem?
    private var pendingGather: DispatchWorkItem?
    private var lastClickNode: NodeID?
    private var lastClickTimestamp: TimeInterval?
    /// The latest Gather click's item, until a plain click: the window's,
    /// which the tree shares, else the view's own.
    var latestGatherClick = LatestGatherClick()
    private var pointerEventMonitor: Any?

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    init(
        resolve: @escaping (CGPoint) -> NodeID?,
        select: @escaping (NodeID) -> Void,
        activate: @escaping (NodeID) -> Void,
        gather: @escaping (NodeID) -> () -> Bool,
        canGather: @escaping (NodeID) -> Bool,
        isGathered: @escaping (NodeID) -> Bool,
        gatherModeEnabled: Bool,
        quickLook: @escaping (NodeID) -> Void,
        canOpenView: @escaping (NodeID) -> Bool,
        openView: @escaping (NodeID) -> Void,
        reveal: @escaping (NodeID) -> Void,
        openInApplication: @escaping (NodeID) -> Void,
        handlesContextMenu: Bool,
        diagnosticContext: String,
        canInspect: @escaping (NodeID) -> Bool = { _ in true },
        groupMenu: @escaping (NodeID) -> (closes: Bool, enabled: Bool)? = { _ in nil },
        openGroup: @escaping (NodeID) -> Void = { _ in },
        isInGatheredSubtree: @escaping (NodeID) -> Bool = { _ in false }
    ) {
        self.isInGatheredSubtree = isInGatheredSubtree
        self.canInspect = canInspect
        self.groupMenu = groupMenu
        self.openGroup = openGroup
        self.resolve = resolve
        self.select = select
        self.activate = activate
        self.gather = gather
        self.canGather = canGather
        self.isGathered = isGathered
        self.gatherModeEnabled = gatherModeEnabled
        self.quickLook = quickLook
        self.canOpenView = canOpenView
        self.openView = openView
        self.reveal = reveal
        self.openInApplication = openInApplication
        self.handlesContextMenu = handlesContextMenu
        self.diagnosticContext = diagnosticContext
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            chartDetails?.dismiss()
            removePointerEventMonitor()
        } else {
            installPointerEventMonitorIfNeeded()
        }
        PointerEventDiagnostics.shared.log(
            "\(diagnosticContext) viewDidMoveToWindow"
                + " view=\(String(describing: ObjectIdentifier(self)))"
                + " attached=\(window != nil)"
                + " frame=\(frame.pointerDiagnosticText)"
                + " bounds=\(bounds.pointerDiagnosticText)"
                + " superview=\(superview.map { String(describing: type(of: $0)) } ?? "nil")"
        )
    }

    private func installPointerEventMonitorIfNeeded() {
        guard pointerEventMonitor == nil else { return }
        pointerEventMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel, .keyDown]
        ) { [weak self] event in
            guard let self, self.inputEnabled,
                  event.window === self.window,
                  !self.isHiddenOrHasHiddenAncestor else {
                return event
            }
            // The mouse Back and Forward buttons, pressed anywhere in the
            // window, cancel a pending Gather click, as on Windows.
            if event.type == .otherMouseDown {
                if event.isMouseHistoryButton {
                    self.pendingGather?.cancel(); self.pendingGather = nil
                    self.lastClickNode = nil; self.lastClickTimestamp = nil
                }
                return event
            }
            // F6 focuses the chart shown, from any focused control, once the
            // chart takes keyboard focus (D10 decision).
            if event.type == .keyDown {
                guard event.keyCode == 97, self.acceptsFirstResponder,
                      event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty
                else { return event }
                self.window?.makeFirstResponder(self)
                return nil
            }
            if event.type == .scrollWheel {
                if self.visibleRect.intersection(self.bounds).contains(self.convert(event.locationInWindow, from: nil)) { self.scrolled() }
                return event
            }
            let contextClick = event.type == .rightMouseDown || event.modifierFlags.contains(.control)
            if contextClick { self.chartDetails?.dismiss() }
            else if self.chartDetails?.contains(event) == true { return event }
            let point = self.convert(event.locationInWindow, from: nil)
            // Only the exposed region: a row scrolled partly out of its pane
            // must leave the clipped part's clicks to the views shown there.
            // visibleRect can reach past the view's own bounds, over its whole
            // pane, so a member row took every press in the pane.
            guard self.visibleRect.intersection(self.bounds).contains(point),
                  let node = self.resolve(point) else {
                return event
            }
            PointerEventDiagnostics.shared.log(
                "\(self.diagnosticContext) eventMonitor"
                    + " view=\(String(describing: ObjectIdentifier(self)))"
                    + " type=\(event.type.pointerDiagnosticName)"
                    + " clickCount=\(event.clickCount)"
                    + " location=\(point.pointerDiagnosticText)"
                    + " accepted node=\(node.rawValue)"
            )
            switch event.type {
            case .leftMouseDown:
                if event.modifierFlags.contains(.control),
                   self.handlesContextMenu {
                    self.rightMouseDown(with: event)
                } else {
                    self.mouseDown(with: event)
                }
            case .rightMouseDown:
                self.rightMouseDown(with: event)
            default:
                return event
            }
            return nil
        }
    }

    private func removePointerEventMonitor() {
        guard let pointerEventMonitor else { return }
        NSEvent.removeMonitor(pointerEventMonitor)
        self.pointerEventMonitor = nil
    }

    func dismantle() {
        chartDetails?.dismantle(); chartDetails = nil
        removePointerEventMonitor()
        pendingGather?.cancel()
        pendingGather = nil
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard inputEnabled else { return nil }
        // AppKit gives the point in the superview's coordinates.
        let local = convert(point, from: superview)
        if let popup = chartDetails?.popup, popup.frame.contains(local) { return popup.hitTest(local) }
        guard let event = NSApp.currentEvent else {
            return nil
        }
        let clickCountDescription =
            event.type == .leftMouseDown || event.type == .rightMouseDown
                ? String(event.clickCount)
                : "n/a"
        PointerEventDiagnostics.shared.log(
            "\(diagnosticContext) hitTest"
                + " view=\(String(describing: ObjectIdentifier(self)))"
                + " type=\(event.type.pointerDiagnosticName)"
                + " clickCount=\(clickCountDescription)"
                + " point=\(point.pointerDiagnosticText)"
                + " bounds=\(bounds.pointerDiagnosticText)"
                + " frame=\(frame.pointerDiagnosticText)"
                + " handlesContextMenu=\(handlesContextMenu)"
        )
        guard bounds.contains(local) else {
            PointerEventDiagnostics.shared.log("\(diagnosticContext) hitTest rejected=outside-bounds")
            return nil
        }
        let isPrimaryClick =
            event.type == .leftMouseDown
                && (handlesContextMenu || !event.modifierFlags.contains(.control))
        let isSecondaryClick =
            handlesContextMenu && event.type == .rightMouseDown
        guard isPrimaryClick || isSecondaryClick else {
            PointerEventDiagnostics.shared.log("\(diagnosticContext) hitTest rejected=event-policy")
            return nil
        }
        PointerEventDiagnostics.shared.log(
            "\(diagnosticContext) hitTest chartPoint=\(local.pointerDiagnosticText)"
        )
        guard let node = resolve(local) else {
            PointerEventDiagnostics.shared.log("\(diagnosticContext) hitTest rejected=no-node")
            return nil
        }
        PointerEventDiagnostics.shared.log(
            "\(diagnosticContext) hitTest accepted node=\(node.rawValue)"
        )
        return self
    }

    override func mouseDown(with event: NSEvent) {
        guard inputEnabled else { return }
        PointerEventDiagnostics.shared.log(
            "\(diagnosticContext) mouseDown"
                + " view=\(String(describing: ObjectIdentifier(self)))"
                + " clickCount=\(event.clickCount)"
                + " timestamp=\(event.timestamp)"
                + " location=\(convert(event.locationInWindow, from: nil).pointerDiagnosticText)"
        )
        if event.modifierFlags.contains(.control) {
            rightMouseDown(with: event)
            return
        }
        let point = convert(event.locationInWindow, from: nil)
        guard let node = resolve(point) else {
            PointerEventDiagnostics.shared.log("\(diagnosticContext) mouseDown rejected=no-node")
            return
        }
        // A click focuses the chart, so the chart keys follow it (D11 decision).
        if acceptsFirstResponder { window?.makeFirstResponder(self) }
        chartDetails?.show(node, at: point, keyboard: true)
        commitPendingGather(beforeClickOn: node)
        let repeatedWithinDoubleClickInterval: Bool
        if lastClickNode == node, let lastClickTimestamp {
            repeatedWithinDoubleClickInterval =
                event.timestamp - lastClickTimestamp <= NSEvent.doubleClickInterval
        } else {
            repeatedWithinDoubleClickInterval = false
        }
        // A multi-click counts only on the item the preceding click resolved
        // to; on another item it is a first click (lastClickNode is nil after
        // commitPendingGather committed the other item's Gather).
        if lastClickNode == node, event.clickCount >= 2 || repeatedWithinDoubleClickInterval {
            PointerEventDiagnostics.shared.log(
                "\(diagnosticContext) mouseDown action=activate node=\(node.rawValue)"
            )
            pendingGather?.cancel()
            pendingGather = nil
            // Keeps lastClickNode, so a further AppKit multi-click on this item
            // activates again; the timestamp fallback needs a new first click.
            lastClickTimestamp = nil
            activate(node)
            return
        }
        PointerEventDiagnostics.shared.log(
            "\(diagnosticContext) mouseDown action=select-or-gather node=\(node.rawValue)"
        )
        lastClickNode = node
        lastClickTimestamp = event.timestamp
        // Command, the macOS form of Ctrl, is the Gather modifier; Shift is
        // not (M1).
        let gatherInput = gatherModeEnabled || event.modifierFlags.contains(.command)
        let selected = selection()
        if !gatherInput {
            latestGatherClick.node = nil
            // On a chart, a plain repeat click on the selected item deselects
            // it, and a double-click still opens it (reversing D2
            // there).
            if let deselect, selected == node {
                deselect()
                return
            }
        }
        // A Gather click selects its item at once and toggles it after the
        // double-click interval, which a double-click cancels to activate
        // instead (D1 decision, "Select now, toggle after").
        select(node)
        if canGather(node), gatherInput {
            // On a chart, a Gather click that adds its item gathers a
            // gatherable, ungathered selection with it, but never one the
            // latest Gather click made, whose own toggle may still be on its
            // way; one that removes its item deselects it once the toggle runs.
            let removes = isGathered(node)
            let companion = deselect == nil || removes ? nil : selected.flatMap {
                $0 != node && $0 != latestGatherClick.node && canGather($0) && !isGathered($0) ? $0 : nil
            }
            latestGatherClick.node = node
            pendingGather?.cancel()
            // Bound now, run after the double-click interval.
            let toggleCompanion = companion.map(gather), toggle = gather(node)
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                _ = toggleCompanion?()
                // A click Clear, Remove or a run ended deselects nothing.
                let toggled = toggle()
                if removes, toggled, self.selection() == node { self.deselect?() }
                self.pendingGather = nil
                self.lastClickNode = nil
                self.lastClickTimestamp = nil
            }
            pendingGather = work
            DispatchQueue.main.asyncAfter(
                deadline: .now() + NSEvent.doubleClickInterval,
                execute: work
            )
        }
    }

    /// lastClickNode is the pending Gather's item. A click of either button on
    /// another item commits that Gather at once, as KDE and Windows do, so the
    /// newer click neither cancels it nor loses its selection when it fires.
    /// A right-click on the pending item itself leaves it pending; that item
    /// menu's Gather entry then cancels it (performGather).
    private func commitPendingGather(beforeClickOn node: NodeID) {
        guard let pendingGather, lastClickNode != node else { return }
        pendingGather.perform()
        pendingGather.cancel() // Skips the scheduled run.
    }

    override func rightMouseDown(with event: NSEvent) {
        guard inputEnabled else { return }
        chartDetails?.dismiss()
        let point = convert(event.locationInWindow, from: nil)
        PointerEventDiagnostics.shared.log(
            "\(diagnosticContext) rightMouseDown"
                + " view=\(String(describing: ObjectIdentifier(self)))"
                + " clickCount=\(event.clickCount)"
                + " location=\(point.pointerDiagnosticText)"
        )
        guard let node = resolve(point) else {
            PointerEventDiagnostics.shared.log("\(diagnosticContext) rightMouseDown rejected=no-node")
            return
        }
        PointerEventDiagnostics.shared.log(
            "\(diagnosticContext) rightMouseDown action=context-menu node=\(node.rawValue)"
        )
        commitPendingGather(beforeClickOn: node)
        if let group = groupMenu(node) {
            contextNode = node
            select(node)
            let menu = NSMenu()
            menu.autoenablesItems = false
            // The first entry opens the group's page, or closes it when open.
            let entry = NSMenuItem(title: ProductText.render(ProductMessage(group.closes ? .graph_types_all : .graph_types_open)),
                action: #selector(performOpenGroup), keyEquivalent: "")
            entry.target = self
            entry.isEnabled = group.enabled
            entry.identifier = NSUserInterfaceItemIdentifier(group.closes ? "chart.close-type" : "chart.select-type")
            menu.addItem(entry)
            NSMenu.popUpContextMenu(menu, with: event, for: self)
            return
        }
        let objects = smallerObjectsMenu(node)
        guard objects != nil || canInspect(node) else { return }
        contextNode = node
        contextGatherClick = lastClickNode == node ? pendingGather : nil
        select(node)
        // The item menu (D4 decision): the double-click action first, then Open,
        // Quick Look (M4), Reveal, a separator and the Gather entry; an entry
        // that cannot apply is disabled, never hidden. A Smaller Objects
        // group's menu puts Expand, or Collapse when its page is open, first,
        // and disables the item entries (D6).
        let menu = NSMenu()
        menu.autoenablesItems = false
        func add(_ title: String, _ action: Selector, enabled: Bool = true, identifier: String? = nil) {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            item.isEnabled = enabled
            item.identifier = identifier.map { NSUserInterfaceItemIdentifier($0) }
            menu.addItem(item)
        }
        if let objects {
            add(ProductText.render(ProductMessage(objects.collapses ? .aggregate_collapse : .aggregate_expand)),
                #selector(performToggleMemberPage), enabled: objects.enabled,
                identifier: objects.collapses ? "item.menu.collapse" : "item.menu.expand")
        }
        let item = objects == nil
        add(ProductText.render(ProductMessage(.navigation_open_view)), #selector(performOpenView),
            enabled: item && canOpenView(node))
        add(ProductText.render(ProductMessage(.open_label)), #selector(performOpenInApplication),
            enabled: item, identifier: "item.open")
        add(ProductText.render(ProductMessage(.inspection_quick_look)), #selector(performQuickLook), enabled: item)
        add(ProductText.render(ProductMessage(.inspection_reveal_in_finder)), #selector(performReveal), enabled: item)
        menu.addItem(.separator())
        add(GatherMenuEntry.title(gathered: isGathered(node), inGatheredSubtree: isInGatheredSubtree(node)),
            #selector(performGather), enabled: item && canGather(node), identifier: "chart.menu.gather")
        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }

    @objc private func performToggleMemberPage() {
        guard let contextNode else { return }
        toggleMemberPage(contextNode)
    }

    @objc private func performOpenGroup() {
        guard let contextNode else { return }
        openGroup(contextNode)
    }

    @objc private func performOpenInApplication() {
        guard let contextNode else { return }
        openInApplication(contextNode)
    }

    @objc private func performOpenView() {
        guard let contextNode else { return }
        openView(contextNode)
    }

    @objc private func performQuickLook() {
        guard let contextNode else { return }
        quickLook(contextNode)
    }

    @objc private func performGather() {
        guard let contextNode else { return }
        // The entry is definitive: its item ends in the
        // state its label named when the menu opened. A Gather click still
        // pending on the item is cancelled rather than toggling it again; one
        // whose toggle ran while the menu was open already gave that state.
        if let click = contextGatherClick, !click.isCancelled {
            guard click === pendingGather else { return }
            click.cancel()
            pendingGather = nil; lastClickNode = nil; lastClickTimestamp = nil
        }
        _ = gather(contextNode)()
    }

    @objc private func performReveal() {
        guard let contextNode else { return }
        reveal(contextNode)
    }
}

struct SunburstPanel: View {
    @ObservedObject var model: ScanViewModel
    @ObservedObject var types: TreemapTypesModel
    let layout: [SunburstSegment]
    @Binding var hoveredNode: NodeID?

    @Environment(\.locale) private var locale
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.displayScale) private var displayScale

    private struct ResizeContext: Equatable {
        let layout: [SunburstSegment]
        let scan: ScanID?
        let revision: Revision
        let root: NodeID
        let selectedType: String?
        let capacity: CapacityPresentation?
        let name: String
        let bytes: UInt64
        let locale: String
        let dark: Bool
        let scale: CGFloat
    }

    private var chartLayout: [SunburstSegment] { types.state.enabled ? types.sunburstSegments : layout }

    private var resizeContext: ResizeContext {
        ResizeContext(layout: chartLayout, scan: model.chartScanIdentity,
            revision: model.visualizationRevision, root: model.focusedNode,
            selectedType: model.selectedFileType,
            capacity: model.capacityPresentation,
            name: model.focusedName, bytes: model.focusedBytes,
            locale: locale.identifier, dark: colorScheme == .dark, scale: displayScale)
    }

    var body: some View {
        VStack(spacing: 0) {
            TreemapGroupingControls(types: types, identifierPrefix: "sunburst", retry: model.retryTreemapTypes)
            ChartResizeSurface(context: resizeContext, preview: .fixed) { _, interactive, rasterizing in
                SunburstDrawing(model: model, types: types, layout: chartLayout, hoveredNode: $hoveredNode,
                    interactive: interactive, rasterizing: rasterizing)
            }
            .needing(SunburstDrawing.need(model: model))
        }
        .onChange(of: types.state.version) { _, _ in hoveredNode = nil }
    }
}

/// Keep the expensive segment subtree independent of the changing outer viewport.
/// Its inputs stay constant during preview; model/hover changes still update it.
/// The Sunburst's need: the square whose centre circle holds the centre's
/// content (its subview, at its own size), with the capacity ring around it.
struct SunburstChartNeed: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Void) -> CGSize {
        let content = subviews.first?.sizeThatFits(.unspecified) ?? .zero
        let side = (max(content.width, content.height) / SunburstGeometry.centerFraction).rounded(.up)
            + 2 * SunburstGeometry.ringOverhang
        return CGSize(width: side, height: side)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Void) {
        for subview in subviews {
            subview.place(at: CGPoint(x: bounds.midX, y: bounds.midY), anchor: .center, proposal: .unspecified)
        }
    }
}

/// Every size text the size format gives, laid over one another: as a need,
/// room for the widest (M12).
struct WidestSize: View {
    @Environment(\.locale) private var locale

    var body: some View {
        ZStack {
            ForEach(ByteText.cachedWidthSamples(locale: locale), id: \.self) { Text(verbatim: $0).fixedSize() }
        }
    }
}

struct SunburstDrawing: View {
    @ObservedObject var model: ScanViewModel
    @ObservedObject var types: TreemapTypesModel
    let layout: [SunburstSegment]
    @Binding var hoveredNode: NodeID?
    let interactive: Bool
    let rasterizing: Bool
    /// The item under the pointer, or the folder in view over the center.
    @State private var calloutCandidate: NodeID?
    /// The candidate whose callout shows: after the hover delay, until the
    /// pointer leaves or scrolls (D14 decision).
    @State private var calloutNode: NodeID?
    /// Its text, resolved once when the delay ends.
    @State private var calloutText: ChartCalloutText?
    /// A state object, so its initial value is made once, not at each creation of the view.
    @StateObject private var layoutCache = SunburstLayoutCache()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Constant colours, held rather than made per segment per draw.
    private static let highlightShade = Color(white: 0.70)
    private static let operatedFill = Color.black.opacity(0.90)
    private static let typeMatchOverlay = Color.black.opacity(0.3)
    private static let typeOtherOverlay = Color.white.opacity(0.5)

    var body: some View {
        let _ = layoutCache.update(layout)
        let highlightedNodeIDs = layoutCache.highlighted(root: hoveredNode)
        // The capacity presentation, computed once per body rather than at
        // each of its four reads.
        let capacity = model.capacityPresentation
        VStack(spacing: 16) {
            // The chart takes the largest square its area leaves inside the
            // capacity ring, and the area is at least what the centre needs:
            // its size text whole at the widest the size format gives (M12).
            GeometryReader { area in
                let side = max(0, min(area.size.width, area.size.height) - 2 * SunburstGeometry.ringOverhang)
                chart(side: side, capacity: capacity, highlightedNodeIDs: highlightedNodeIDs)
                    .frame(width: area.size.width, height: area.size.height)
            }
            .needing(SunburstChartNeed { Self.centerNeed(model: model, capacity: capacity) })
            Self.legendRow(model: model, capacity: capacity)
        }
        .padding(.vertical, 16)
        .padding(.horizontal, 18)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .allowsHitTesting(interactive)
        .onChange(of: interactive) { _, active in
            if !active { layoutCache.pointer.point = nil; hoveredNode = nil; calloutCandidate = nil }
        }
    }

    /// The drawing's need, in its smallest presentation: the chart's square
    /// for its centre, and the legend row below it.
    static func need(model: ScanViewModel) -> some View {
        let capacity = model.capacityPresentation
        return VStack(spacing: 16) {
            SunburstChartNeed { centerNeed(model: model, capacity: capacity) }
            legendRow(model: model, capacity: capacity)
        }
        .padding(.vertical, 16)
        .padding(.horizontal, 18)
    }

    /// The centre's content at its widest: the name's line, the widest size
    /// text the size format gives, the metric and the parent action.
    private static func centerNeed(model: ScanViewModel, capacity: CapacityPresentation?) -> some View {
        VStack(spacing: 4) {
            OneLine().font(.headline)
            WidestSize().font(.title3.monospacedDigit())
            Text(centerMetric(model: model, capacity: capacity)).font(.caption2).fixedSize()
            if model.canGoToParent {
                Label(ProductText.render(ProductMessage(.navigation_parent_short)), systemImage: "arrow.up")
                    .font(.caption2).fixedSize()
            }
        }
    }

    private static func centerMetric(model: ScanViewModel, capacity: CapacityPresentation?) -> String {
        capacity?.allocationExceedsUsed == true
            ? ProductText.render(ProductMessage(.capacity_overlap_note))
            : (model.resultIsComplete
               ? model.metricLabel.lowercased()
               : ProductText.render(ProductMessage(.chart_partial_metric, arguments: ["metric": model.metricLabel.lowercased()])))
    }

    /// The capacity legend under the chart, with the elapsed time at its
    /// trailing side where both fit beside each other, else below it.
    @ViewBuilder
    private static func legendRow(model: ScanViewModel, capacity: CapacityPresentation?) -> some View {
        let legend = CapacityLegend(
            hasCapacity: capacity != nil,
            complete: capacity?.isFinal == true,
            scanEnded: model.scanHasEnded
        )
        if let timing = model.scanTiming {
            ViewThatFits(in: .horizontal) {
                // The hidden copy keeps the legend centred under the chart.
                HStack(spacing: 18) {
                    ScanElapsedView(timing: timing).hidden().accessibilityHidden(true)
                    Spacer(minLength: 0)
                    legend.fixedSize()
                    Spacer(minLength: 0)
                    ScanElapsedView(timing: timing)
                }
                VStack(spacing: 8) {
                    legend
                    ScanElapsedView(timing: timing).fixedSize()
                }
            }
        } else {
            legend
        }
    }

    @ViewBuilder
    private func chart(side: CGFloat, capacity: CapacityPresentation?, highlightedNodeIDs: Set<NodeID>) -> some View {
        ZStack {
            // One canvas draws every segment. A SwiftUI view per segment
            // (several shapes, a hit shape and an accessibility element
            // each) made every layout pass and resize take seconds to
            // minutes on a home-folder scan. Pointer input stays
            // with the native overlay below, Smaller Objects included, and
            // segment accessibility is vended natively.
            Canvas { context, canvasSize in
                drawSegments(in: &context, size: canvasSize, highlightedNodeIDs: highlightedNodeIDs)
            }
            .accessibilityHidden(true)
            if !rasterizing {
                SunburstSegmentAccessibility(
                    segments: layout,
                    selectedNode: model.selectedNode,
                    enabled: interactive,
                    activate: { id in
                        guard let segment = layoutCache.segment(id, in: layout) else { return }
                        activate(segment)
                    }
                )
            }
            if !rasterizing {
                ItemInteractionOverlay(
                    resolve: { point in
                        layoutCache.hitTest(point, chartSide: side, segments: layout)?.id
                    },
                    select: { id in
                        guard let segment = layoutCache.segment(id, in: layout) else {
                            return
                        }
                        select(segment)
                    },
                    activate: { id in
                        guard let segment = layoutCache.segment(id, in: layout) else {
                            return
                        }
                        activate(segment)
                    },
                    gather: { model.bindGather(at: $0) },
                    canGather: { model.canGather(at: $0) },
                    isGathered: { model.isGathered($0) },
                    gatherModeEnabled: model.gatherModeEnabled,
                    quickLook: {
                        model.selectedNode = $0
                        model.quickLookSelection()
                    },
                    canOpenView: { model.canOpenView(at: $0) },
                    openView: { model.openView(at: $0) },
                    reveal: {
                        model.selectedNode = $0
                        model.revealSelection()
                    },
                    openInApplication: model.openInApplication,
                    isInGatheredSubtree: { model.isInGatheredSubtree($0) },
                    canInspect: { !types.state.enabled || types.member($0) != nil },
                    groupMenu: model.typeGroupMenu,
                    openGroup: model.openOrCloseTypeGroup,
                    smallerObjectsMenu: model.smallerObjectsMenu,
                    toggleMemberPage: model.toggleMemberPage,
                    deselect: { model.selectedNode = nil },
                    inputEnabled: interactive,
                    handlesContextMenu: true,
                    diagnosticContext: "sunburst",
                    scrolled: { calloutNode = nil },
                    keyTargets: layoutCache.keyTargets,
                    selection: { model.selectedNode }
                )
                .accessibilityHidden(true)
            }
            // The callout follows the pointer in its own layer, which alone
            // observes it, so a move within one segment redraws only the
            // callout.
            SunburstCalloutLayer(pointer: layoutCache.pointer, interactive: interactive,
                node: calloutNode, candidate: calloutCandidate, text: calloutText, side: side)
                .allowsHitTesting(false)
                // Drawn above every other layer here, the capacity ring
                // and the center included, whatever their order; it takes
                // no pointer input, so they keep theirs.
                .zIndex(1)
            if let capacity {
                CapacityRing(presentation: capacity)
                    .padding(-SunburstGeometry.ringOverhang)
            }
            Button {
                // The second click of each pair does nothing, so a double-click
                // goes up one level. clickCount is defined only for mouse events.
                if let event = NSApp.currentEvent, event.type == .leftMouseUp,
                   event.clickCount > 0, event.clickCount.isMultiple(of: 2) { return }
                model.goToParent()
            } label: {
                VStack(spacing: 4) {
                Text(verbatim: centerName).font(.headline).lineLimit(1)
                Text(ByteText.format(centerBytes)).font(.title3.monospacedDigit())
                Text(Self.centerMetric(model: model, capacity: capacity))
                    .font(.caption2).foregroundStyle(.secondary)
                if model.canGoToParent {
                    Label(ProductText.render(ProductMessage(.navigation_parent_short)), systemImage: "arrow.up").font(.caption2)
                }
                }
            }
            .buttonStyle(.plain)
            .disabled(!interactive || !model.canGoToParent)
            .modifier(PressedByReturn { model.goToParent() })
            .frame(width: side * SunburstGeometry.centerFraction, height: side * SunburstGeometry.centerFraction)
            .accessibilityLabel(AppText.chartCenterAccessibilityLabel(
                name: centerName,
                bytes: ByteText.format(centerBytes),
                canGoToParent: model.canGoToParent
            ))
            .accessibilityIdentifier("sunburst.center")
            .accessibilityCustomContent(Text(model.metricLabel), Text(ByteText.exact(centerBytes)))
        }
        .frame(width: side, height: side)
        .contentShape(Rectangle())
        .onContinuousHover { phase in
            guard interactive else { return }
            switch phase {
            case let .active(point):
                layoutCache.pointer.point = point
                let next = layoutCache.hitTest(point, chartSide: side, segments: layout)?.id
                if hoveredNode != next { hoveredNode = next }
                // The center button's circle shows the folder in view's
                // callout.
                let center = hypot(point.x - side / 2, point.y - side / 2) <= side * SunburstGeometry.centerFraction / 2
                let candidate = next ?? (center ? centerNode : nil)
                if calloutCandidate != candidate { calloutCandidate = candidate }
            case .ended:
                layoutCache.pointer.point = nil
                hoveredNode = nil
                calloutCandidate = nil
            }
        }
        .task(id: calloutCandidate) {
            calloutNode = nil
            guard let candidate = calloutCandidate else { return }
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            calloutText = model.chartCallout(candidate)
            calloutNode = candidate
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("sunburst.chart")
        .animation(
            reduceMotion ? nil : .easeInOut(duration: 0.16),
            value: hoveredNode
        )
    }

    /// The center's callout target: the type-grouped chart's root group, or
    /// the folder in view.
    private var centerNode: NodeID {
        guard types.state.enabled, let root = types.graph?.nodes.first else { return model.focusedNode }
        return NodeID(rawValue: root.id)
    }

    /// Paints each segment in layout order: fill, hover darkening, File
    /// types emphasis, the gathered folder's shade, operation shading,
    /// outline, then the hidden-depth teeth; gathered outlines follow every
    /// segment. The paths are the layout cache's, built once per layout and
    /// canvas size.
    private func drawSegments(in context: inout GraphicsContext, size: CGSize,
                              highlightedNodeIDs: Set<NodeID>) {
        let paths = layoutCache.paths(layout, in: CGRect(origin: .zero, size: size))
        // Resolve the adaptive outline colors once per draw. Resolving an
        // AppKit dynamic color for each of thousands of strokes dominated the
        // drawing time.
        let outlines = SegmentOutlineColors(resolvingIn: context.environment)
        // Read once per draw; each segment's gathered and operated states are
        // asked once, and the gathered ones are noted for the second pass
        // rather than every segment asked again there.
        let selectedNode = model.selectedNode
        let selectedType = types.state.enabled ? model.selectedFileType : nil
        layoutCache.gatheredScratch.removeAll(keepingCapacity: true)
        for (index, segment) in layout.enumerated() {
            let id = segment.node.id
            let path = paths.outlines[index]
            context.fill(path, with: .color(SunburstPalette.color(branch: segment.branch, depth: segment.node.depth)))
            if highlightedNodeIDs.contains(id) {
                var darkened = context
                darkened.blendMode = .multiply
                darkened.fill(path, with: .color(Self.highlightShade))
            }
            if let overlay = fileTypeOverlay(for: id, selectedType: selectedType) {
                context.fill(path, with: .color(overlay))
            }
            if model.isShadedAsGathered(segment.node) {
                GatheredShade.draw(path, in: &context, fill: outlines.gatheredShade, accent: outlines.gathered,
                    onAccent: outlines.onAccent, hatch: { layoutCache.hatch(at: index, in: $0) })
            }
            let operated = model.isOperated(id)
            let gathered = model.isGathered(id)
            if operated {
                context.fill(path, with: .color(Self.operatedFill))
            }
            let selected = selectedNode == id
            context.stroke(path, with: .color(operated ? outlines.operated : selected ? outlines.selected : outlines.normal),
                lineWidth: gathered || selected ? 3 : 1.25)
            if let teeth = paths.teeth[index] {
                context.fill(teeth, with: .color(SunburstPalette.overflowColor))
            }
            if gathered && !operated { layoutCache.gatheredScratch.append(index) }
        }
        // Gathered segments no run has changed keep their colour under the
        // Treemap's black-edged accent band, drawn after every segment so a
        // later neighbour never covers it; operated ones keep their black fill.
        for index in layoutCache.gatheredScratch {
            let path = paths.outlines[index]
            context.stroke(path, with: .color(.black), lineWidth: 4.5)
            context.stroke(path, with: .color(outlines.gathered), lineWidth: 2.5)
        }
    }

    private var centerName: String {
        guard let root = types.graph?.nodes.first else { return model.focusedName }
        return root.nameMessage.map { ProductText.render($0) } ?? root.name
    }
    private var centerBytes: UInt64 { types.graph?.nodes.first?.bytes ?? model.focusedBytes }

    private func activate(_ segment: SunburstSegment) {
        PointerEventDiagnostics.shared.log(
            "sunburst activate node=\(segment.id.rawValue)"
                + " name=\(segment.node.name.debugDescription)"
                + " aggregateMembers=\(segment.aggregateMemberCount)"
        )
        // A Smaller Objects group opens its member page (D6).
        model.selectSunburstItem(segment.node, activate: true)
    }

    /// Selects only. Gather comes from the overlay's own `gather` (a Gather
    /// click or the menu), so opening the menu or clicking an item that cannot
    /// be gathered selects it without toggling.
    private func select(_ segment: SunburstSegment) {
        PointerEventDiagnostics.shared.log(
            "sunburst select node=\(segment.id.rawValue)"
                + " name=\(segment.node.name.debugDescription)"
                + " gatherMode=\(model.gatherModeEnabled)"
                + " modifiers=\(NSEvent.modifierFlags.rawValue)"
        )
        model.selectSunburstItem(segment.node, activate: false)
    }

    /// `selectedType` is the draw's selected type while grouped. The node's
    /// type comes through the graph's index, not a search per segment, and the
    /// colours are held.
    private func fileTypeOverlay(for node: NodeID, selectedType: String?) -> Color? {
        if types.state.enabled {
            guard let selectedType else { return nil }
            return types.graphNode(node.rawValue)?.type == selectedType ? Self.typeMatchOverlay : Self.typeOtherOverlay
        }
        return switch model.fileTypeRegionEmphasis(for: node) {
        case .normal: nil
        case .selected: Self.typeMatchOverlay
        }
    }
}

/// The Sunburst's hover callout: the candidate's, after the hover delay, where
/// the pointer rests. It alone observes the pointer, so a move within one
/// segment redraws only this layer, not the segments.
private struct SunburstCalloutLayer: View {
    @ObservedObject var pointer: SunburstPointer
    let interactive: Bool
    let node: NodeID?
    let candidate: NodeID?
    let text: ChartCalloutText?
    let side: CGFloat

    var body: some View {
        if let callout = shownCallout {
            ChartHoverCallout(
                text: callout.text,
                anchorRect: CGRect(
                    x: callout.point.x - 0.5,
                    y: callout.point.y - 0.5,
                    width: 1,
                    height: 1
                ),
                viewport: CGRect(x: 0, y: 0, width: side, height: side),
                verticalPlacement: .pointerHalf,
                accessibilityIdentifier: "sunburst.hover-label"
            )
            .id(callout.node)
            .transition(.opacity.combined(with: .scale(scale: 0.98)))
        }
    }

    private var shownCallout: (point: CGPoint, node: NodeID, text: ChartCalloutText)? {
        guard interactive else { return nil }
        guard let point = pointer.point, let node, node == candidate, let text else { return nil }
        return (point, node, text)
    }
}

/// Sunburst segment accessibility, vended natively: one
/// `NSAccessibilityElement` per segment, built only when an accessibility
/// client asks and rebuilt when the layout changes, so layout passes and
/// resizes don't carry thousands of SwiftUI accessibility views. Each element
/// keeps the former SwiftUI element's role, identifier, label, value,
/// selection, frame (the arc's bounds) and activation point.
struct SunburstSegmentAccessibility: NSViewRepresentable {
    let segments: [SunburstSegment]
    let selectedNode: NodeID?
    let enabled: Bool
    let activate: (NodeID) -> Void

    func makeNSView(context: Context) -> SunburstSegmentAccessibilityView {
        SunburstSegmentAccessibilityView()
    }

    func updateNSView(_ view: SunburstSegmentAccessibilityView, context: Context) {
        view.update(segments: segments, selectedNode: selectedNode, enabled: enabled, activate: activate)
    }
}

final class SunburstSegmentAccessibilityView: NSView {
    private(set) var selectedNode: NodeID?
    /// False while the chart isn't accepting input, such as during a resize;
    /// segments then report themselves disabled to accessibility.
    private(set) var enabled = true
    private var segments: [SunburstSegment] = []
    private var activate: (NodeID) -> Void = { _ in }
    private var elements: [SunburstSegmentAccessibilityElement]?

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func update(segments: [SunburstSegment], selectedNode: NodeID?, enabled: Bool,
                activate: @escaping (NodeID) -> Void) {
        if segments != self.segments {
            self.segments = segments
            elements = nil
            NSAccessibility.post(element: self, notification: .layoutChanged)
        }
        self.selectedNode = selectedNode
        self.enabled = enabled
        self.activate = activate
    }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .group }
    override func accessibilityIdentifier() -> String { "sunburst.segments" }

    override func accessibilityChildren() -> [Any]? {
        if let elements { return elements }
        let unit = CGRect(x: 0, y: 0, width: 1, height: 1)
        let built = segments.map { segment in
            let angle = (segment.start.radians + segment.end.radians) / 2
            let radius = (segment.innerFraction + segment.outerFraction) / 4
            return SunburstSegmentAccessibilityElement(
                id: segment.node.id,
                identifier: "sunburst.segment.\(segment.node.id.rawValue)",
                label: segment.aggregateMemberCount == 0
                    ? segment.node.name
                    : AppText.smallerObjectsAccessibilityLabel(count: segment.aggregateMemberCount),
                value: AppText.segmentAccessibilityValue(
                    bytes: ByteText.format(segment.node.bytes),
                    depth: segment.node.depth,
                    incomplete: segment.node.incomplete,
                    hiddenLevels: segment.node.hasHiddenDescendants ? segment.node.hiddenDescendantDepth : 0
                ),
                unitFrame: SunburstSegmentShape(
                    startAngle: segment.start, endAngle: segment.end,
                    innerFraction: segment.innerFraction, outerFraction: segment.outerFraction
                ).path(in: unit).boundingRect,
                unitActivation: CGPoint(x: 0.5 + radius * cos(angle), y: 0.5 + radius * sin(angle)),
                owner: self
            )
        }
        elements = built
        return built
    }

    /// A rectangle in unit chart coordinates, in screen coordinates.
    func screenRect(_ unit: CGRect) -> NSRect {
        guard let window else { return .zero }
        let local = CGRect(x: bounds.minX + unit.minX * bounds.width, y: bounds.minY + unit.minY * bounds.height,
                           width: unit.width * bounds.width, height: unit.height * bounds.height)
        return window.convertToScreen(convert(local, to: nil))
    }

    func screenPoint(_ unit: CGPoint) -> NSPoint {
        screenRect(CGRect(origin: unit, size: .zero)).origin
    }

    /// Activates the segment, as a double click does. Ignored while the chart
    /// isn't accepting input, such as during a resize.
    func press(_ id: NodeID) -> Bool {
        guard enabled else { return false }
        activate(id)
        return true
    }
}

final class SunburstSegmentAccessibilityElement: NSAccessibilityElement {
    private let id: NodeID
    private let identifier: String
    private let label: String
    private let value: String
    private let unitFrame: CGRect
    private let unitActivation: CGPoint
    private weak var owner: SunburstSegmentAccessibilityView?

    init(id: NodeID, identifier: String, label: String, value: String, unitFrame: CGRect,
         unitActivation: CGPoint, owner: SunburstSegmentAccessibilityView) {
        self.id = id
        self.identifier = identifier
        self.label = label
        self.value = value
        self.unitFrame = unitFrame
        self.unitActivation = unitActivation
        self.owner = owner
        super.init()
    }

    override func accessibilityRole() -> NSAccessibility.Role? { .button }
    override func accessibilityIdentifier() -> String { identifier }
    override func accessibilityLabel() -> String? { label }
    override func accessibilityValue() -> Any? { value }
    override func accessibilityParent() -> Any? { owner }
    override func isAccessibilityElement() -> Bool { true }

    // AppKit calls accessibility on the main thread.
    override func isAccessibilitySelected() -> Bool {
        let owner = owner, id = id
        return MainActor.assumeIsolated { owner?.selectedNode == id }
    }

    override func isAccessibilityEnabled() -> Bool {
        let owner = owner
        return MainActor.assumeIsolated { owner?.enabled ?? false }
    }

    override func accessibilityFrame() -> NSRect {
        let owner = owner, unitFrame = unitFrame
        return MainActor.assumeIsolated { owner?.screenRect(unitFrame) ?? .zero }
    }

    override func accessibilityActivationPoint() -> NSPoint {
        let owner = owner, unitActivation = unitActivation
        return MainActor.assumeIsolated { owner?.screenPoint(unitActivation) ?? .zero }
    }

    override func accessibilityPerformPress() -> Bool {
        let owner = owner, id = id
        return MainActor.assumeIsolated { owner?.press(id) ?? false }
    }
}

/// Segment outline colors resolved for one draw's appearance. Black needs no
/// resolving; the others follow the window's appearance and the system accent
/// colour, so each draw resolves them.
struct SegmentOutlineColors {
    let operated = Color.black
    let gathered: Color
    let selected: Color
    let normal: Color
    let onAccent: Color
    /// The gathered shade's fill: the accent at 40%, made once per draw
    /// rather than once per shaded segment.
    let gatheredShade: Color

    init(resolvingIn environment: EnvironmentValues) {
        func resolved(_ color: Color) -> Color { Color(color.resolve(in: environment)) }
        gathered = resolved(.accentColor)
        selected = resolved(Color(nsColor: .labelColor))
        normal = resolved(Color(nsColor: .windowBackgroundColor)).opacity(0.9)
        onAccent = resolved(Color(nsColor: .alternateSelectedControlTextColor))
        gatheredShade = gathered.opacity(0.4)
    }
}

/// Everything drawn under a gathered folder: the accent at 40%, and
/// a hatch of thin diagonal accent lines, each edged by an on-accent line,
/// 7 points apart on one grid across the chart, so it reads where every file
/// shares one colour, as on Windows.
/// The lines run top-left to bottom-right, against the map's type-emphasis
/// hatch; `sparing` keeps them off the map's block labels.
enum GatheredShade {
    static let spacing: CGFloat = 7

    /// The hatch of an area with these bounds: its lines and their edges. It
    /// depends on the bounds alone, so a caller holds it while they last.
    struct Hatch: Equatable {
        let lines: Path
        let edges: Path
    }

    static func hatch(in bounds: CGRect) -> Hatch {
        var lines = Path(), edges = Path()
        // Each line keeps x - y at a multiple of the spacing.
        var offset = (floor((bounds.minX - bounds.maxY) / spacing)) * spacing
        while offset <= bounds.maxX - bounds.minY {
            lines.move(to: CGPoint(x: offset + bounds.minY, y: bounds.minY))
            lines.addLine(to: CGPoint(x: offset + bounds.maxY, y: bounds.maxY))
            edges.move(to: CGPoint(x: offset + 2 + bounds.minY, y: bounds.minY))
            edges.addLine(to: CGPoint(x: offset + 2 + bounds.maxY, y: bounds.maxY))
            offset += spacing
        }
        return Hatch(lines: lines, edges: edges)
    }

    /// `heldHatch` gives the hatch for the area's bounds from the caller's held
    /// ones; `fill` is the accent at 40%, which the caller holds.
    static func draw(_ area: Path, in context: inout GraphicsContext, fill: Color, accent: Color, onAccent: Color,
                     sparing: Path? = nil, hatch heldHatch: (CGRect) -> Hatch) {
        context.fill(area, with: .color(fill))
        let bounds = area.boundingRect
        guard bounds.width > 0, bounds.height > 0 else { return }
        let hatch = heldHatch(bounds)
        var hatched = context
        hatched.clip(to: area)
        if let sparing { hatched.clip(to: sparing, options: .inverse) }
        hatched.stroke(hatch.lines, with: .color(accent), lineWidth: 1.5)
        hatched.stroke(hatch.edges, with: .color(onAccent), lineWidth: 1)
    }
}

enum SunburstGeometry {
    /// The centre circle's diameter, a share of the chart's side.
    static let centerFraction: CGFloat = 0.27
    /// How far the capacity ring lies outside the chart's square.
    static let ringOverhang: CGFloat = 13
}

// Production paint surface shared by the panel and offscreen raster measurements.
// Geometry, labels and selection outlines are supplied by the shared layout model.
struct TreemapPaintLayer: View {
    @ObservedObject var model: ScanViewModel
    @ObservedObject var types: TreemapTypesModel
    let layout: TreemapLayoutResult
    let labels: [TreemapWorkspaceLabel]
    let labelText: [NodeID: String]
    let outline: TreemapSelectionOutline?
    let selectedMembers: Set<NodeID>
    let highlighted: Set<NodeID>
    /// Held once, not rebuilt per block per render: each block's
    /// shading, an unknown match's outline and an aggregate's inner outline.
    private static let blockShading = Gradient(stops: [
        .init(
            color: .white.opacity(0.22),
            location: 0
        ),
        .init(color: .clear, location: 0.42),
        .init(
            color: .black.opacity(0.52),
            location: 1
        ),
    ])
    private static let unknownMatchStroke = StrokeStyle(lineWidth: 1, dash: [1, 3])
    private static let aggregateStroke = StrokeStyle(lineWidth: 1, dash: [3, 3])
    /// Constant colours, held rather than made per block per render.
    private static let noMatchFill = Color.black.opacity(0.72)
    private static let partialHatchStroke = Color.white.opacity(0.6)
    private static let dimFill = Color.black.opacity(0.48)
    private static let operatedFill = Color.black.opacity(0.90)
    private static let containerStroke = Color.black.opacity(0.72)
    private static let blockStroke = Color.black.opacity(0.68)
    private static let aggregateOutline = Color.white.opacity(0.78)
    private static let labelBackground = Color.black.opacity(0.62)
    private static let gatheredShadeFill = Color.accentColor.opacity(0.4)
    private static let onAccent = Color(nsColor: .alternateSelectedControlTextColor)
    @StateObject private var paintCache = TreemapPaintCache()

    /// A partial match's hatch for a block's rectangle.
    static func partialHatch(in rect: CGRect) -> Path {
        var hatch = Path()
        var x = rect.minX - rect.height
        while x < rect.maxX {
            hatch.move(to: CGPoint(x: x, y: rect.maxY))
            hatch.addLine(to: CGPoint(x: x + rect.height, y: rect.minY))
            x += 8
        }
        return hatch
    }

    var body: some View {
    Canvas { context, _ in
    // Directly gathered items no run has changed keep their colour under an
    // accent outline and stay undimmed; operated items keep their black fill.
    let outlined = { (id: NodeID) in model.isGathered(id) && !model.isOperated(id) }
    // Each block's fill and hover fill, made once per layout and grouping.
    let fills = paintCache.blockFills(of: layout, grouped: types.state.enabled)
    for (index, block) in layout.blocks.enumerated() where block.rect.width > 0 && block.rect.height > 0 {
        let depth = block.item.node.depth
        let gutter = min(1.25, 0.5 + CGFloat(max(0, depth - 1)) * 0.08)
        let rect = block.rect.insetBy(dx: gutter, dy: gutter)
        guard rect.width > 0, rect.height > 0 else { continue }
        let fill = highlighted.contains(block.id) ? fills.highlighted[index] : fills.base[index]
        context.fill(Path(rect), with: .color(fill))

        if rect.width >= 3, rect.height >= 3 {
            let radius = max(1, hypot(rect.width, rect.height) * 0.72)
            let center = CGPoint(
                x: rect.minX + rect.width * 0.38,
                y: rect.minY + rect.height * 0.34
            )
            context.fill(
                Path(rect),
                with: .radialGradient(
                    Self.blockShading,
                    center: center,
                    startRadius: 0,
                    endRadius: radius
                )
            )
        }
        if let region = types.regions[block.id] {
            switch region.match {
            case .inactive: break
            case .none:
                context.fill(Path(rect), with: .color(Self.noMatchFill))
            case .match:
                context.stroke(Path(rect.insetBy(dx: 2, dy: 2)), with: .color(.white), lineWidth: 2)
            case .partial:
                // Held per block while its rectangle lasts.
                let hatch = paintCache.partialHatch(for: block.id, in: rect, layout: layout)
                var clipped = context
                clipped.clip(to: Path(rect))
                clipped.stroke(hatch, with: .color(Self.partialHatchStroke), lineWidth: 1)
            case .unknown:
                context.stroke(Path(rect.insetBy(dx: 2, dy: 2)), with: .color(.white),
                    style: Self.unknownMatchStroke)
            }
        }
        if types.state.enabled, outline == nil, model.selectedNode != nil {
            if selectedMembers.contains(block.id) {
                context.stroke(Path(rect.insetBy(dx: 1.5, dy: 1.5)), with: .color(.white), lineWidth: 2)
            } else if !model.isInGatheredSubtree(block.id) || model.isOperated(block.id) {
                // Gathered members and those inside a gathered folder stay
                // undimmed, as the hierarchy's gathered blocks do.
                context.fill(Path(rect), with: .color(Self.dimFill))
            }
        }
        if model.isOperated(block.id) {
            context.fill(Path(rect), with: .color(Self.operatedFill))
        }
    }

    // The gathered shades and outlines are built once per layout, focus and
    // gathered state, not per render.
    if paintCache.needsGathered(layout: layout, version: model.gatheredVersion, focus: model.focusedNode) {
        // Everything drawn under a gathered folder: one shade per outermost
        // shaded item on the blocks' paths, the whole view when it is inside a
        // gathered folder, under the outlines and clear of the labels.
        if !model.gatheredFiles.isEmpty {
            let containers = paintCache.containerRects(of: layout)
            for block in layout.blocks {
                // The ancestry runs from the folder in view to the block itself.
                guard let outer = block.item.ancestry.dropLast().first(where: { model.isShadedAsGathered($0) })
                        ?? (model.isShadedAsGathered(block.item.node) ? block.id : nil),
                      paintCache.outermost.insert(outer).inserted else { continue }
                let rect = outer == block.id ? block.rect
                    : outer == block.item.ancestry.first ? layout.viewport : containers[outer] ?? .zero
                if rect.width > 0, rect.height > 0 { paintCache.shades.append(rect) }
            }
            paintCache.outermost.removeAll(keepingCapacity: true)
        }
        // Gathered blocks, leaf or folder, and a gathered folder in view.
        for block in layout.blocks where outlined(block.id) { paintCache.gathered.append(block.rect) }
        for container in layout.containers where outlined(container.id) { paintCache.gathered.append(container.rect) }
        if outlined(model.focusedNode) { paintCache.gathered.append(layout.viewport) }
        paintCache.gathered.removeAll { $0.width <= 0 || $0.height <= 0 }
        paintCache.builtGathered()
    }
    let shades = paintCache.shades
    if !shades.isEmpty {
        GatheredShade.draw(paintCache.shadeArea, in: &context, fill: Self.gatheredShadeFill, accent: .accentColor,
            onAccent: Self.onAccent, sparing: labels.isEmpty ? nil : paintCache.labelled(labels),
            hatch: { paintCache.hatch(in: $0) })
    }

    for container in layout.containers where container.rect.width > 1
        && container.rect.height > 1 {
        let inset = min(1.5, CGFloat(container.depth) * 0.18)
        let rect = container.rect.insetBy(dx: inset, dy: inset)
        context.stroke(
            Path(rect),
            with: .color(Self.containerStroke),
            lineWidth: container.depth <= 2 ? 2.25 : 1.25
        )

    }

    for block in layout.blocks where block.rect.width > 0 && block.rect.height > 0 {
        let depth = block.item.node.depth
        let gutter = min(1.25, 0.5 + CGFloat(max(0, depth - 1)) * 0.08)
        let rect = block.rect.insetBy(dx: gutter, dy: gutter)
        guard rect.width > 0, rect.height > 0 else { continue }
        context.stroke(
            Path(rect),
            with: .color(
                model.isOperated(block.id)
                    ? .black
                    : model.selectedNode == block.id
                        ? .primary
                        : Self.blockStroke
            ),
            lineWidth: model.isOperated(block.id)
                || model.selectedNode == block.id
                ? 3
                : 1.25
        )
        if block.item.aggregateMemberCount > 0 {
            context.stroke(
                Path(rect.insetBy(dx: 3, dy: 3)),
                with: .color(Self.aggregateOutline),
                style: Self.aggregateStroke
            )
        }

    }
    for label in labels {
        let rect = label.bounds.cgRect
        context.fill(Path(rect), with: .color(Self.labelBackground))
        context.draw(Text(verbatim: labelText[label.id] ?? "")
            .font(TreemapLayoutCache.labelTextFont).foregroundStyle(.white),
            at: CGPoint(x: rect.minX + 4, y: rect.midY), anchor: .leading)
    }
    let gathered = paintCache.gathered
    if let bounds = outline?.bounds?.cgRect {
        // Dim everything outside the selected block, the gathered blocks and
        // the shaded ones. One inverse clip of their union leaves nested
        // blocks undimmed; the union is held while its parts last.
        var dimmed = context
        dimmed.clip(to: paintCache.undimmed(around: bounds), options: .inverse)
        dimmed.fill(Path(layout.viewport), with: .color(Self.dimFill))
    }
    // Over the dim and under the selection outline. The black edges keep the
    // accent visible on every chart colour, the accent's own hue included.
    for rect in gathered {
        let band = Path(rect.insetBy(dx: min(2.25, rect.width / 2), dy: min(2.25, rect.height / 2)))
        context.stroke(band, with: .color(.black), lineWidth: 4.5)
        context.stroke(band, with: .color(.accentColor), lineWidth: 2.5)
    }
    if let bounds = outline?.bounds?.cgRect {
        context.stroke(Path(bounds.insetBy(dx: 1.5, dy: 1.5)), with: .color(.black), lineWidth: 3)
        context.stroke(Path(bounds.insetBy(dx: 1.5, dy: 1.5)), with: .color(.white), lineWidth: 1)
    }
    }
    }
}

/// What a map paint layer keeps between renders: the container
/// rectangles of one layout, built when a render with something gathered
/// first needs them and again for another layout; and the gathered shade's
/// hatch, built again for other bounds. An observable object only so that the
/// layer holds it as a state object; it publishes nothing.
///
/// It also holds each block's fill and hover fill, for one layout and
/// grouping; the gathered shades, their area and the gathered rectangles, for
/// one layout, focus and model gathered version, refilled in their kept
/// capacity when any of those changes; the labels' path, for one set of
/// labels; the dim's union, for one outline and gathered build; and each
/// partially matching block's hatch, for its rectangle, dropped by a new layout.
@MainActor
final class TreemapPaintCache: ObservableObject {
    private var containerLayout: TreemapLayoutResult?
    private var containers: [NodeID: CGRect] = [:]
    private var shadeHatch: (bounds: CGRect, hatch: GatheredShade.Hatch)?
    var gathered: [CGRect] = []
    var shades: [CGRect] = []
    var outermost: Set<NodeID> = []
    private(set) var shadeArea = Path()
    private var gatheredKey: (layout: TreemapLayoutResult, version: UInt64, focus: NodeID)?
    private var gatheredBuild = 0
    private var undimmedPath: (bounds: CGRect, build: Int, path: Path)?
    private var labelledPath: (labels: [TreemapWorkspaceLabel], path: Path)?
    private var fillsKey: (layout: TreemapLayoutResult, grouped: Bool)?
    private var fills: (base: [Color], highlighted: [Color]) = ([], [])
    private var hatchLayout: TreemapLayoutResult?
    private var partialHatches: [NodeID: (rect: CGRect, hatch: Path)] = [:]

    /// Each block's fill, and its fill under the hover, in layout order.
    func blockFills(of layout: TreemapLayoutResult, grouped: Bool) -> (base: [Color], highlighted: [Color]) {
        if let fillsKey, fillsKey.layout == layout, fillsKey.grouped == grouped { return fills }
        let base = layout.blocks.map { block in
            TreemapHierarchyPalette.color(family: grouped ? block.item.branch : block.colorBranch,
                depth: grouped ? 1 : block.item.node.depth)
        }
        fills = (base, base.map { $0.opacity(0.72) })
        fillsKey = (layout, grouped)
        return fills
    }

    /// Whether the gathered shades and rectangles need building for this key.
    /// A new key empties them, keeping their capacity, for the caller to fill
    /// and finish with `builtGathered()`.
    func needsGathered(layout: TreemapLayoutResult, version: UInt64, focus: NodeID) -> Bool {
        if let gatheredKey, gatheredKey.layout == layout, gatheredKey.version == version, gatheredKey.focus == focus {
            return false
        }
        gatheredKey = (layout, version, focus)
        shades.removeAll(keepingCapacity: true)
        gathered.removeAll(keepingCapacity: true)
        return true
    }

    /// Builds the shades' area once they are filled.
    func builtGathered() {
        var area = Path()
        shades.forEach { area.addRect($0) }
        shadeArea = area
        gatheredBuild += 1
    }

    /// The union an outline's dim leaves out: the outline's bounds, the
    /// gathered rectangles and the shades.
    func undimmed(around bounds: CGRect) -> Path {
        if let undimmedPath, undimmedPath.bounds == bounds, undimmedPath.build == gatheredBuild {
            return undimmedPath.path
        }
        var path = Path(bounds)
        gathered.forEach { path.addRect($0) }
        shades.forEach { path.addRect($0) }
        undimmedPath = (bounds, gatheredBuild, path)
        return path
    }

    /// The labels' rectangles, which the shade spares.
    func labelled(_ labels: [TreemapWorkspaceLabel]) -> Path {
        if let labelledPath, labelledPath.labels == labels { return labelledPath.path }
        var path = Path()
        labels.forEach { path.addRect($0.bounds.cgRect) }
        labelledPath = (labels, path)
        return path
    }

    /// A partially matching block's hatch for its rectangle.
    func partialHatch(for id: NodeID, in rect: CGRect, layout: TreemapLayoutResult) -> Path {
        if hatchLayout != layout {
            hatchLayout = layout
            partialHatches.removeAll(keepingCapacity: true)
        }
        if let held = partialHatches[id], held.rect == rect { return held.hatch }
        let hatch = TreemapPaintLayer.partialHatch(in: rect)
        partialHatches[id] = (rect, hatch)
        return hatch
    }

    func containerRects(of layout: TreemapLayoutResult) -> [NodeID: CGRect] {
        if containerLayout != layout {
            containerLayout = layout
            containers = Dictionary(layout.containers.lazy.map { ($0.id, $0.rect) }, uniquingKeysWith: { first, _ in first })
        }
        return containers
    }

    func hatch(in bounds: CGRect) -> GatheredShade.Hatch {
        if let shadeHatch, shadeHatch.bounds == bounds { return shadeHatch.hatch }
        let hatch = GatheredShade.hatch(in: bounds)
        shadeHatch = (bounds, hatch)
        return hatch
    }
}

private struct TreemapPanel: View {
    @ObservedObject var model: ScanViewModel
    @ObservedObject var tree: TreemapTreeModel
    @ObservedObject var types: TreemapTypesModel
    @Binding var hoveredNode: NodeID?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.locale) private var locale
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.displayScale) private var displayScale
    /// A state object, so its initial value is made once, not at each creation of the view.
    @StateObject private var layoutCache = TreemapLayoutCache()

    private struct ResizeContext: Equatable {
        let items: [VisualizationItem]
        let identity: String
        let locale: String
        let dark: Bool
        let scale: CGFloat
    }

    /// The tree context, revision and grouping the map shows. A body builds
    /// it once for the resize context and the details' context.
    private var chartIdentity: String {
        "\(String(describing: tree.state.context))-\(model.visualizationRevision)-\(types.state.enabled)-\(types.state.selectedType)-\(types.state.page)"
    }

    private func resizeContext(identity: String) -> ResizeContext {
        ResizeContext(items: chartItems, identity: identity,
            locale: locale.identifier, dark: colorScheme == .dark, scale: displayScale)
    }

    private var chartItems: [VisualizationItem] {
        types.state.enabled ? types.items : model.visualizationItems
    }

    /// A file-type group selects, as on the Sunburst, so a Gather click or a
    /// right-click on it only selects it (D5 and D7 decisions); a double-click opens it.
    private func select(_ id: NodeID) {
        if types.state.enabled {
            if types.graph?.groupTarget(id.rawValue) != nil { model.selectedNode = id; return }
            guard types.member(id) != nil else { return }
        }
        model.clickTreemapNode(id)
    }

    var body: some View {
        let identity = chartIdentity
        let tile = TreemapLayoutCache.labelledTileNeed(locale: locale)
        VStack(spacing: 0) {
            TreemapGroupingControls(types: types, retry: model.retryTreemapTypes)
            TreemapMembersPane(model: model, types: types)
            ChartResizeSurface(context: resizeContext(identity: identity)) { size, interactive, rasterizing in
                let viewport = CGRect(origin: .zero, size: size)
                let layout = layoutCache.layout(
                    items: chartItems,
                    in: viewport.insetBy(dx: 18, dy: 18),
                    minimumBlockSize: 6,
                    revision: model.visualizationRevision,
                    focusedNode: model.focusedNode
                )
                let labels = layoutCache.labels
                let workspace = layoutCache.workspace
                // Grouped, only a selected file-type group is outlined; a
                // selected file marks its members instead. The group is found
                // in the model's graph, not in one made per body.
                let outlined = types.state.enabled
                    ? model.selectedNode.flatMap { types.graph?.groupTarget($0.rawValue) != nil ? $0 : nil }
                    : model.selectedNode
                // The revealed path's IDs once per tree version, the selected
                // members once per selection and graph, and the hover's
                // presentation once per hovered item and layout.
                let outline = outlined.flatMap { workspace?.selection($0, ancestry: tree.revealedPathIDs) }
                let selectedMembers = model.selectedNode.map { types.selectedMembers($0) } ?? []
                let highlighted = layoutCache.highlightedIDs(hovering: hoveredNode)
                let hoverTarget = layoutCache.hoverPresentation(hovering: hoveredNode)
                // The selection note, when the selected item is not drawn as its own block.
                let note: String? = if let outline, outline.representation != .exact {
                    outline.representation == .containingAncestor
                        ? ProductText.render(ProductMessage(.workspace_containing_outline, arguments: [
                            "name": outline.represented.flatMap { model.visualizationItem($0) }?.node.name ?? ""]))
                        : workspaceText("workspace.unrepresented")
                } else if types.state.enabled, outline == nil, model.selectedNode != nil, selectedMembers.isEmpty {
                    workspaceText("workspace.unrepresented")
                } else { nil }

                ZStack {
                    TreemapPaintLayer(model: model, types: types, layout: layout,
                        labels: labels, labelText: layoutCache.labelText, outline: outline,
                        selectedMembers: selectedMembers, highlighted: highlighted)
                }
                .contentShape(Rectangle())
                .accessibilityElement(children: .contain)
                .accessibilityLabel(ProductText.render(ProductMessage(types.state.enabled
                    ? .graph_grouping_file_type : .treemap_colors_hierarchy)))
                .accessibilityIdentifier("treemap.chart")
                .accessibilityChildren {
                    if interactive {
                        ZStack(alignment: .topLeading) {
                            ForEach(labels, id: \.id) { label in
                                Button { select(label.id) } label: {
                                    Text(verbatim: layoutCache.labelText[label.id] ?? "")
                                }
                                .accessibilityIdentifier("treemap.label.\(label.id.rawValue)")
                                .accessibilityAddTraits(model.selectedNode == label.id ? .isSelected : [])
                                .frame(width: label.bounds.cgRect.width, height: label.bounds.cgRect.height)
                                .position(x: label.bounds.cgRect.midX, y: label.bounds.cgRect.midY)
                            }
                            ForEach(layoutCache.interactiveBlocks()) { block in
                                Button { if block.item.aggregateMemberCount > 0 { activate(block) } else { select(block.id) } } label: {
                                    Text(block.item.node.name)
                                }
                                .accessibilityLabel(accessibilityLabel(for: block))
                                .accessibilityValue(accessibilityValue(for: block))
                                .accessibilityIdentifier("treemap.block.\(block.id.rawValue)")
                                .accessibilityAddTraits(model.selectedNode == block.id ? .isSelected : [])
                                .frame(width: block.rect.width, height: block.rect.height)
                                .position(x: block.rect.midX, y: block.rect.midY)
                            }
                            if let hoverTarget {
                                Text(hoverTarget.name)
                                    .accessibilityValue(ByteText.format(hoverTarget.bytes))
                                    .accessibilityIdentifier("treemap.hover-label")
                            }
                        }
                        .frame(width: size.width, height: size.height)
                    }
                }
                // Over the map's corner, outside the synthetic chart children and
                // under the input overlay, which takes every press on a map item.
                // A short map can cut the note short and the details popup can
                // cover it, so its tooltip gives the full text.
                .overlay {
                    if let note {
                        Text(verbatim: note).font(.caption).padding(6).background(.regularMaterial)
                            .help(note)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                            .accessibilityIdentifier("treemap.selection-disclosure")
                    }
                }
                // After the note, so the map beneath it keeps its hover.
                .onContinuousHover { phase in
                    guard interactive else { hoveredNode = nil; return }
                    switch phase {
                    case let .active(point):
                        let next = workspace?.hitTest(x: point.x, y: point.y, labels: labels)
                        if hoveredNode != next { hoveredNode = next }
                    case .ended:
                        hoveredNode = nil
                    }
                }
                .allowsHitTesting(interactive)
                // Keep native details outside the synthetic chart accessibility children.
                .overlay {
                    if !rasterizing {
                        interactionOverlay(workspace: workspace, labels: labels, layout: layout, interactive: interactive,
                            identity: identity)
                            .accessibilityHidden(false)
                    }
                }
                .onChange(of: interactive) { _, active in
                    if !active { hoveredNode = nil }
                }
                .animation(
                    reduceMotion ? nil : .easeInOut(duration: 0.16),
                    value: hoveredNode
                )
            }
            // A tile with its size label, inside the map's margin (M12).
            .needing(Color.clear.frame(width: tile.width, height: tile.height))
        }
        .onChange(of: types.state.enabled) { _, _ in hoveredNode = nil }
        .onChange(of: types.state.selectedType) { _, _ in hoveredNode = nil }
        .onChange(of: types.state.page) { _, _ in hoveredNode = nil }
    }

    private func interactionOverlay(workspace: TreemapWorkspaceGeometry?, labels: [TreemapWorkspaceLabel], layout: TreemapLayoutResult, interactive: Bool,
                                    identity: String) -> ItemInteractionOverlay {
        ItemInteractionOverlay(
            resolve: { point in
                workspace?.hitTest(x: point.x, y: point.y, labels: labels)
            },
            // A Smaller Objects group's ID is its display ID, so its clicks
            // select it and its double-click opens its member page (D6).
            select: { select($0) },
            activate: { id in
                if types.state.enabled {
                    if let member = types.member(id) { model.select(member, activate: true) }
                    else { model.activateTypeGroup(id) }
                    return
                }
                guard let item = model.visualizationItem(id) else { return }
                model.select(item.node, activate: true)
            },
            gather: { model.bindGather(at: $0) },
            canGather: { model.canGather(at: $0) },
            isGathered: { model.isGathered($0) },
            gatherModeEnabled: model.gatherModeEnabled,
            quickLook: {
                model.selectedNode = $0
                model.quickLookSelection()
            },
            canOpenView: { model.canOpenView(at: $0) },
            openView: { model.openView(at: $0) },
            reveal: {
                model.selectedNode = $0
                model.revealSelection()
            },
            openInApplication: model.openInApplication,
            isInGatheredSubtree: { model.isInGatheredSubtree($0) },
            canInspect: { !types.state.enabled || types.member($0) != nil },
            groupMenu: model.typeGroupMenu,
            openGroup: model.openOrCloseTypeGroup,
            smallerObjectsMenu: model.smallerObjectsMenu,
            toggleMemberPage: model.toggleMemberPage,
            escape: { model.closeMemberPage() },
            deselect: { model.selectedNode = nil },
            inputEnabled: interactive,
            detailContext: identity,
            // The chart keys' stops are the items a click selects, Smaller
            // Objects included, but not the file-type root (D11 decision).
            detailTargets: layoutCache.detailTargets(excluding: types.graph?.nodes.first?.id),
            detailText: { id in
                guard let item = types.state.enabled ? types.items.first(where: { $0.id == id })
                        : model.visualizationItem(id) else { return nil }
                if let synthetic = ChartItemDetails.synthetic(item: item.sharedTreemapItem, graph: types.state.enabled ? types.graph : nil) {
                    return TreemapTreeDetailText.synthetic(synthetic, metric: model.metricLabel, incomplete: item.node.incomplete)
                }
                guard let details = await tree.details(for: id) else { return nil }
                return TreemapTreeDetailText.make(details, root: model.scanDisplayPath, metric: model.metricLabel)
            },
            detailRect: { id in
                labels.first(where: { $0.id == id })?.bounds.cgRect
                    ?? layout.blocks.first(where: { $0.id == id })?.rect
                    ?? layout.containers.first(where: { $0.id == id })?.rect
            },
            selection: { model.selectedNode }
        )
    }

    /// A Smaller Objects block opens its member page (D6).
    private func activate(_ block: TreemapBlock) {
        model.select(block.item.node, activate: true)
    }

    private func accessibilityLabel(for block: TreemapBlock) -> String {
        block.item.aggregateMemberCount == 0
            ? block.item.node.name
            : AppText.smallerObjectsAccessibilityLabel(count: block.item.aggregateMemberCount)
    }

    private func accessibilityValue(for block: TreemapBlock) -> String {
        let value = AppText.segmentAccessibilityValue(
            bytes: ByteText.format(block.item.weight),
            depth: block.item.node.depth,
            incomplete: block.item.node.incomplete,
            hiddenLevels: block.item.node.hasHiddenDescendants
                ? block.item.node.hiddenDescendantDepth
                : 0
        )
        let disclosure = types.regions[block.id].map { region -> String in
            guard region.match != .inactive else { return "" }
            return workspaceText("workspace.type-\(region.match.rawValue)")
                .replacingOccurrences(of: "{matching}", with: ByteText.format(region.matchingBytes))
                .replacingOccurrences(of: "{total}", with: ByteText.format(region.fileBytes))
        } ?? ""
        let detail = disclosure.isEmpty ? value
            : ProductText.render(ProductMessage(.list_join, arguments: ["first": value, "second": disclosure]))
        return detail
    }
}

struct TreemapHoverPresentation: Equatable {
    let id: NodeID
    let name: String
    let bytes: UInt64
    let rect: CGRect
}

enum TreemapHoverResolver {
    static func make(
        hoveredNode: NodeID?,
        items: [VisualizationItem],
        layout: TreemapLayoutResult
    ) -> TreemapHoverPresentation? {
        guard let hoveredNode else { return nil }
        return make(item: items.first(where: { $0.id == hoveredNode }), viewport: layout.viewport) {
            layout.blocks.first(where: { $0.id == hoveredNode })?.rect
                ?? layout.containers.first(where: { $0.id == hoveredNode })?.rect
        }
    }

    /// The presentation of a hovered item the caller has found, with its
    /// block's or container's rectangle, such as through the layout cache's
    /// indexes.
    static func make(item: VisualizationItem?, viewport: CGRect,
                     rect regionRect: () -> CGRect?) -> TreemapHoverPresentation? {
        guard let item else { return nil }
        let rect = regionRect() ?? (item.node.depth == 0 ? viewport : nil)
        guard let rect, rect.width > 0, rect.height > 0 else { return nil }
        let name = item.aggregateMemberCount == 0
            ? item.node.name
            : AppText.smallerObjectsAccessibilityLabel(count: item.aggregateMemberCount)
        return TreemapHoverPresentation(
            id: item.id,
            name: name,
            bytes: item.weight,
            rect: rect
        )
    }
}

/// A chart hover callout's lines (D14 decision): name, kind and size, then
/// the full path, or for a group the line saying it has no path.
struct ChartCalloutText: Equatable {
    let name: String
    let detail: String
    let path: String
}

private struct ChartHoverCallout: View {
    let text: ChartCalloutText
    let anchorRect: CGRect
    let viewport: CGRect
    var verticalPlacement: ChartHoverCalloutVerticalPlacement = .automatic
    let accessibilityIdentifier: String

    var body: some View {
        // The callout takes its lines' own size, no wider than the chart
        // leaves it (M12).
        ChartHoverCalloutLayout(anchorRect: anchorRect, viewport: viewport, verticalPlacement: verticalPlacement) {
            callout
        }
    }

    private var callout: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: text.name)
                .font(.caption.weight(.semibold))
                .lineLimit(1)
                .truncationMode(.middle)
            Text(verbatim: text.detail)
                .font(.caption2)
                .foregroundStyle(.secondary)
            // simplified: two lines, truncated in the middle; a deeper path
            // loses its middle folders. Upgrade: a scrollable path, as the
            // Treemap details popup has.
            Text(verbatim: text.path)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .truncationMode(.middle)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 7))
        .overlay {
            RoundedRectangle(cornerRadius: 7)
                .stroke(Color(nsColor: .separatorColor), lineWidth: 1)
        }
        .shadow(color: .black.opacity(0.32), radius: 5, y: 2)
        // Combined, the callout is static text, whose value accessibility
        // reads; an ignored-children group exposes only its label.
        .accessibilityElement(children: .combine)
        .accessibilityLabel(text.name)
        .accessibilityValue(text.detail + "\n" + text.path)
        .accessibilityIdentifier(accessibilityIdentifier)
    }
}

/// Fills the chart as `position(_:)` would and places its callout where
/// `ChartHoverCalloutPlacement` puts it, at its lines' ideal width, capped at
/// the chart's width less a margin on each side, and at the height its lines
/// take at that width.
private struct ChartHoverCalloutLayout: Layout {
    let anchorRect: CGRect
    let viewport: CGRect
    let verticalPlacement: ChartHoverCalloutVerticalPlacement

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Void) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Void) {
        guard let callout = subviews.first else { return }
        let width = min(callout.sizeThatFits(.unspecified).width, max(0, viewport.width - 24))
        let size = CGSize(width: width, height: callout.sizeThatFits(ProposedViewSize(width: width, height: nil)).height)
        let position = ChartHoverCalloutPlacement.position(anchorRect: anchorRect, viewport: viewport,
                                                           calloutSize: size, verticalPlacement: verticalPlacement)
        callout.place(at: CGPoint(x: bounds.minX + position.x, y: bounds.minY + position.y), anchor: .center,
                      proposal: ProposedViewSize(size))
    }
}

enum ChartHoverCalloutVerticalPlacement {
    case automatic
    case pointerHalf
}

enum ChartHoverCalloutPlacement {
    static let safeGap: CGFloat = 14

    static func position(
        anchorRect: CGRect,
        viewport: CGRect,
        calloutSize: CGSize,
        verticalPlacement: ChartHoverCalloutVerticalPlacement
    ) -> CGPoint {
        let x = min(
            max(anchorRect.midX, viewport.minX + calloutSize.width / 2),
            viewport.maxX - calloutSize.width / 2
        )
        let proposedAbove = anchorRect.minY - calloutSize.height / 2 - safeGap
        let proposedBelow = anchorRect.maxY + calloutSize.height / 2 + safeGap

        switch verticalPlacement {
        case .automatic:
            let y = proposedAbove >= viewport.minY + calloutSize.height / 2
                ? proposedAbove
                : min(proposedBelow, viewport.maxY - calloutSize.height / 2)
            return CGPoint(x: x, y: y)
        case .pointerHalf:
            // Preserve a clear gap from the pointer even when that lets the
            // callout use the chart's surrounding vertical whitespace.
            let y = anchorRect.midY < viewport.midY ? proposedAbove : proposedBelow
            return CGPoint(x: x, y: y)
        }
    }
}

private struct ScanElapsedView: View {
    let timing: ScanTiming
    private let clock = ContinuousClock()

    var body: some View {
        Group {
            if let endedAt = timing.endedAt {
                elapsedLabel(timing.elapsed(at: endedAt))
            } else {
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    elapsedLabel(timing.elapsed(at: clock.now))
                }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(ProductText.render(ProductMessage(.status_elapsed_accessible)))
        .accessibilityIdentifier("scan.elapsed-time")
    }

    private func elapsedLabel(_ elapsed: Duration) -> some View {
        // Formatted once per tick, for the label and its value.
        let text = ElapsedTimeText.format(elapsed)
        return Label {
            Text(text).monospacedDigit()
        } icon: {
            Image(systemName: "stopwatch")
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .help(ProductText.render(ProductMessage(timing.endedAt == nil
            ? .status_elapsed_running_help : .status_elapsed_completed_help)))
        .accessibilityValue(text)
    }
}

private struct CapacityRing: View {
    let presentation: CapacityPresentation
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The unfinished band's outline, held once, not rebuilt per body.
    private static let unfinishedStroke = StrokeStyle(lineWidth: 1.5, dash: [2, 3])
    /// The ring's colours, held rather than made per body.
    private static let trackFill = Color(nsColor: .controlBackgroundColor)
    private static let trackStroke = Color(nsColor: .separatorColor)
    private static let unfinishedFill = Color(nsColor: .tertiaryLabelColor).opacity(0.72)
    private static let unfinishedOutline = Color(nsColor: .windowBackgroundColor).opacity(0.65)

    var body: some View {
        let state = CapacityRingState.make(presentation: presentation)
        ZStack {
            CapacityRingBandShape(startFraction: 0, endFraction: 1, lineWidth: 8)
                .fill(Self.trackFill)
                .overlay {
                    CapacityRingBandShape(startFraction: 0, endFraction: 1, lineWidth: 8)
                        .stroke(Self.trackStroke, lineWidth: 1)
                }
            CapacityRingBandShape(
                startFraction: state.geometry.accountedStart,
                endFraction: state.geometry.accountedEnd,
                lineWidth: 8
            )
            .fill(.tint)
            if state.unfinishedBytes > 0 {
                CapacityRingBandShape(
                    startFraction: state.geometry.unfinishedStart,
                    endFraction: state.geometry.unfinishedEnd,
                    lineWidth: 8
                )
                .fill(Self.unfinishedFill)
                .overlay {
                    CapacityRingBandShape(
                        startFraction: state.geometry.unfinishedStart,
                        endFraction: state.geometry.unfinishedEnd,
                        lineWidth: 8
                    )
                    .stroke(Self.unfinishedOutline, style: Self.unfinishedStroke)
                }
            }
            if state.unaccountedBytes > 0 {
                CapacityRingHatch(
                    startFraction: state.geometry.unaccountedStart,
                    endFraction: state.geometry.unaccountedEnd,
                    lineWidth: 8
                )
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: state)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(ProductText.render(ProductMessage(.capacity_title)))
        .accessibilityValue(state.accessibilityValue)
        .accessibilityIdentifier("capacity.ring")
    }
}

struct CapacityRingGeometry: Hashable, Sendable {
    let accountedStart: Double
    let accountedEnd: Double
    let unfinishedStart: Double
    let unfinishedEnd: Double
    let unaccountedStart: Double
    let unaccountedEnd: Double
    let freeStart: Double
    let freeEnd: Double
}

struct CapacityRingState: Hashable, Sendable {
    let capacityBytes: UInt64
    let usedBytes: UInt64
    let accountedBytes: UInt64
    let unfinishedBytes: UInt64
    let unaccountedBytes: UInt64
    let freeBytes: UInt64
    let geometry: CapacityRingGeometry

    static func make(presentation value: CapacityPresentation) -> CapacityRingState {
        func fraction(_ bytes: UInt64) -> Double {
            guard value.capacityBytes > 0 else { return 0 }
            return Double(bytes) / Double(value.capacityBytes)
        }

        let accountedEnd = fraction(value.accountedBytes)
        let unfinishedEnd = accountedEnd + fraction(value.unfinishedBytes)
        let unaccountedEnd = unfinishedEnd + fraction(value.unaccountedBytes)
        return CapacityRingState(
            capacityBytes: value.capacityBytes,
            usedBytes: value.usedBytes,
            accountedBytes: value.accountedBytes,
            unfinishedBytes: value.unfinishedBytes,
            unaccountedBytes: value.unaccountedBytes,
            freeBytes: value.freeBytes,
            geometry: CapacityRingGeometry(
                accountedStart: 0,
                accountedEnd: accountedEnd,
                unfinishedStart: accountedEnd,
                unfinishedEnd: unfinishedEnd,
                unaccountedStart: unfinishedEnd,
                unaccountedEnd: unaccountedEnd,
                freeStart: unaccountedEnd,
                freeEnd: value.capacityBytes == 0 ? 0 : 1
            )
        )
    }

    var accessibilityValue: String {
        AppText.capacityAccessibilityValue(
            accounted: ByteText.format(accountedBytes),
            unfinished: ByteText.format(unfinishedBytes),
            unaccounted: ByteText.format(unaccountedBytes),
            free: ByteText.format(freeBytes)
        )
    }
}

struct CapacityRingBandShape: Shape {
    let startFraction: Double
    let endFraction: Double
    let lineWidth: CGFloat

    func path(in rect: CGRect) -> Path {
        guard endFraction > startFraction else { return Path() }
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let outerRadius = min(rect.width, rect.height) / 2
        let innerRadius = max(0, outerRadius - lineWidth)
        let start = Angle.degrees(-90 + startFraction * 360)
        let end = Angle.degrees(-90 + endFraction * 360)
        var path = Path()
        path.addArc(center: center, radius: outerRadius, startAngle: start, endAngle: end, clockwise: false)
        path.addArc(center: center, radius: innerRadius, startAngle: end, endAngle: start, clockwise: true)
        path.closeSubpath()
        return path
    }
}

private struct CapacityRingHatch: View {
    let startFraction: Double
    let endFraction: Double
    let lineWidth: CGFloat

    var body: some View {
        CapacityRingBandShape(startFraction: startFraction, endFraction: endFraction, lineWidth: lineWidth)
            .fill(Color(nsColor: .quaternaryLabelColor))
            .overlay {
                Canvas { context, size in
                    let rect = CGRect(origin: .zero, size: size)
                    let clip = CapacityRingBandShape(
                        startFraction: startFraction,
                        endFraction: endFraction,
                        lineWidth: lineWidth
                    ).path(in: rect)
                    context.clip(to: clip)
                    var lines = Path()
                    var offset = -size.height
                    while offset < size.width {
                        lines.move(to: CGPoint(x: offset, y: size.height))
                        lines.addLine(to: CGPoint(x: offset + size.height, y: 0))
                        offset += 5
                    }
                    context.stroke(lines, with: .color(Color(nsColor: .labelColor).opacity(0.72)), lineWidth: 1)
                }
            }
    }
}

private struct CapacityLegend: View {
    let hasCapacity: Bool
    let complete: Bool
    let scanEnded: Bool

    var body: some View {
        // One row where the labels fit side by side, else one under another.
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 18) { labels }
            VStack(alignment: .leading, spacing: 4) { labels }
        }
        .font(.caption2)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var labels: some View {
        Label(ProductText.render(ProductMessage(.capacity_found)), systemImage: "circle.fill").foregroundStyle(.blue)
            .fixedSize()
        if hasCapacity {
            Label(
                ProductText.render(ProductMessage(complete ? .capacity_unaccounted
                    : scanEnded ? .capacity_unscanned_ended : .capacity_not_yet_scanned)),
                systemImage: complete ? "circle.lefthalf.striped.horizontal" : scanEnded ? "stop.circle" : "clock.arrow.circlepath"
            )
                .foregroundStyle(.gray)
                .fixedSize()
            Label(ProductText.render(ProductMessage(.capacity_free)), systemImage: "circle").foregroundStyle(.secondary)
                .fixedSize()
        }
    }
}

private enum RankedListRowID: Hashable {
    case item(NodeID)
    case aggregate(NodeID)
}

private struct RankedListTableRow: Identifiable {
    let id: RankedListRowID
    let item: PresentedNode?
    let aggregate: SmallObjectAggregate?
    let bytes: UInt64
}

struct SunburstStyle {
    let branch: Int
    let depth: Int
}

/// Placed behind a view, runs `action` for a right-click or a Control-click
/// (M2) within it, before the click opens the view's menu (D3 decision).
private struct ContextClickMonitor: NSViewRepresentable {
    let action: () -> Void
    func makeNSView(context: Context) -> MonitorView { MonitorView() }
    func updateNSView(_ view: MonitorView, context: Context) { view.action = action }
    static func dismantleNSView(_ view: MonitorView, coordinator: ()) { view.stop() }

    final class MonitorView: NSView {
        var action: () -> Void = {}
        private var monitor: Any?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.rightMouseDown, .leftMouseDown]) { [weak self] event in
                // visibleRect can reach past the view's own bounds, over its
                // whole pane, so a row would act on another row's right-click.
                guard let self, event.window === self.window, !self.isHiddenOrHasHiddenAncestor,
                      event.type == .rightMouseDown || event.modifierFlags.contains(.control),
                      self.visibleRect.intersection(self.bounds)
                          .contains(self.convert(event.locationInWindow, from: nil)) else { return event }
                self.action()
                return event
            }
        }
        func stop() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }
    }
}

/// Placed behind a split's second pane, gives it half of the split each time
/// it appears: the split keeps the first pane's height from when it was alone,
/// so a pane shown again would open at its minimum.
private struct OpensAtHalf: NSViewRepresentable {
    func makeNSView(context: Context) -> PaneView { PaneView() }
    func updateNSView(_ view: PaneView, context: Context) {}

    final class PaneView: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window != nil else { return }
            // Once the split has laid the pane out.
            DispatchQueue.main.async { [weak self] in
                var view: NSView? = self
                while let current = view, !(current is NSSplitView) { view = current.superview }
                guard let split = view as? NSSplitView else { return }
                split.setPosition((split.bounds.height - split.dividerThickness) / 2, ofDividerAt: 0)
            }
        }
    }
}

private struct ItemList: View {
    @ObservedObject var model: ScanViewModel
    @ObservedObject var types: TreemapTypesModel
    let segmentStyles: [NodeID: SunburstStyle]
    @Binding var hoveredNode: NodeID?
    @Environment(\.colorScheme) private var colorScheme
    @State private var selection: RankedListRowID?
    @State private var selectionAtPress: RankedListRowID?
    /// The press is a multi-click's second or later, which `gatherClick` leaves
    /// to the row's double-click.
    @State private var repeatPress = false
    @State private var pressMonitor: Any?
    @State private var pendingDeselect = PendingDeselect()
    /// The Gather click whose toggle waits out the double-click interval (D1 decision).
    @State private var pendingGather: (id: NodeID, work: DispatchWorkItem)?
    @State private var sortOrder: [KeyPathComparator<RankedListTableRow>] = [
        KeyPathComparator(\.bytes, order: .reverse)
    ]
    @State private var gatheredAction: GatheredFileAction = .move
    /// The results and Gathered panes' minimums, for the split between them.
    @State private var resultsNeed = CGSize.zero
    @State private var gatheredNeed = CGSize.zero

    /// A selected file-type group lists the index's members in their fixed
    /// largest-first order, so Results presents that order and keeps the
    /// retained ranked sort for when the group closes.
    private var fixedOrder: Bool { !(types.graph?.selectedType.isEmpty ?? true) }
    private var shownAscending: Bool { !fixedOrder && model.listSortAscending }

    private var rows: [RankedListTableRow] {
        if let graph = types.graph, !graph.selectedType.isEmpty {
            return graph.members.compactMap { member in
                types.member(member.id).map { RankedListTableRow(id: .item($0.id), item: $0,
                    aggregate: nil, bytes: $0.bytes) }
            }
        }
        // A Smaller Objects group's member page lists its members in place of
        // the ranked items, as on GTK and KDE (D6).
        if model.memberPageGroup != nil {
            return model.memberPageItems.map {
                RankedListTableRow(id: .item($0.id), item: $0, aggregate: nil, bytes: $0.bytes)
            }
        }
        var result: [RankedListTableRow] = []
        result.reserveCapacity(model.rankedListEntries.count + 32)
        for entry in model.rankedListEntries {
            switch entry {
            case let .item(item):
                result.append(RankedListTableRow(
                    id: .item(item.id), item: item, aggregate: nil,
                    bytes: item.bytes
                ))
            case let .aggregate(id):
                // Through the model's index, not a search per group.
                guard let aggregate = model.listAggregate(id) else {
                    continue
                }
                result.append(RankedListTableRow(
                    id: .aggregate(id), item: nil, aggregate: aggregate,
                    bytes: aggregate.bytes
                ))
            }
        }
        return result
    }

    /// The ID of the row `rows` gives `node`, nil when it lists none, found in
    /// the source `rows` reads without building any row.
    private func rowID(of node: NodeID?) -> RankedListRowID? {
        guard let node else { return nil }
        // In a selected type's graph only its listed members carry a member.
        if fixedOrder { return types.member(node).map { .item($0.id) } }
        if model.memberPageGroup != nil {
            return model.memberPageItems.contains(where: { $0.id == node }) ? .item(node) : nil
        }
        // simplified: a linear scan of the ranked entries, O(n) per lookup;
        // upgrade: a position index kept with them, as `listAggregate`'s.
        for entry in model.rankedListEntries {
            switch entry {
            case let .item(item) where item.id == node: return .item(node)
            case .aggregate(node) where model.listAggregate(node) != nil: return .aggregate(node)
            default: continue
            }
        }
        return nil
    }

    /// The row `rows` gives `id`, nil when it lists none, built alone from the
    /// source `rows` reads. It keeps `rows`' and `rowID(of:)`'s
    /// branches and order, so a change to one of the three needs the others.
    private func tableRow(_ id: RankedListRowID) -> RankedListTableRow? {
        let itemRow = { (item: PresentedNode) in
            RankedListTableRow(id: .item(item.id), item: item, aggregate: nil, bytes: item.bytes)
        }
        if fixedOrder {
            guard case let .item(node) = id else { return nil }
            return types.member(node).map(itemRow)
        }
        if model.memberPageGroup != nil {
            guard case let .item(node) = id else { return nil }
            return model.memberPageItems.first(where: { $0.id == node }).map(itemRow)
        }
        // simplified: a linear scan of the ranked entries, O(n) per lookup, as
        // `rowID(of:)`'s; upgrade: a position index kept with them.
        for entry in model.rankedListEntries {
            switch (entry, id) {
            case let (.item(item), .item(node)) where item.id == node: return itemRow(item)
            case let (.aggregate(group), .aggregate(node)) where group == node:
                guard let aggregate = model.listAggregate(node) else { continue }
                return RankedListTableRow(id: id, item: nil, aggregate: aggregate, bytes: aggregate.bytes)
            default: continue
            }
        }
        return nil
    }

    var body: some View {
        VStack(spacing: 0) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    resultsModeMenu
                    Spacer()
                    gatherModeToggle
                }
                VStack(alignment: .leading, spacing: 7) {
                    resultsModeMenu
                    gatherModeToggle
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)

            Divider()

            // Always the split, so the Table is not rebuilt, which would drop
            // its keyboard focus, when the Gathered pane appears or closes.
            // Each pane keeps its own minimum, where the divider stops too (M12).
            let gathered = !model.gatheredFiles.isEmpty
            VSplitView {
                resultModeContent
                    .onMinimumSizeChange { if resultsNeed != $0 { resultsNeed = $0 } }
                    .frame(minHeight: resultsNeed.height)
                if gathered {
                    GatheredFilesPane(
                        model: model,
                        selectedAction: $gatheredAction
                    )
                    .onMinimumSizeChange { if gatheredNeed != $0 { gatheredNeed = $0 } }
                    .frame(minHeight: gatheredNeed.height)
                    .background(OpensAtHalf())
                }
            }
            .frame(minWidth: max(resultsNeed.width, gathered ? gatheredNeed.width : 0),
                   minHeight: resultsNeed.height + (gathered ? SplitMetrics.thinDivider + gatheredNeed.height : 0))
        }
        // On the pane, not the Table: the Table is rebuilt when the results
        // mode changes, and a rebuilt Table's onAppear can run before the old
        // one's onDisappear, which then removed the monitor.
        .onAppear {
            // simplified: sees every left press in the app; it only records
            // the selection and click count, which gatherClick reads after a
            // press on its row. A mouse Back or Forward press in any window
            // cancels a pending Gather click, as on Windows.
            pressMonitor = pressMonitor ?? NSEvent.addLocalMonitorForEvents(
                matching: [.leftMouseDown, .otherMouseDown]
            ) { event in
                if event.type == .leftMouseDown {
                    selectionAtPress = selection
                    repeatPress = event.clickCount > 1
                    deselectAfterPress(event)
                } else if event.isMouseHistoryButton {
                    cancelPendingGather()
                }
                return event
            }
        }
        .onDisappear {
            if let pressMonitor { NSEvent.removeMonitor(pressMonitor) }
            pressMonitor = nil
            pendingDeselect.cancel()
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("scan.item-list")
        .accessibilityCustomContent(Text(ProductText.render(ProductMessage(.results_mode))),
            Text(ProductText.render(ProductMessage(shownAscending ? .sort_ascending : .sort_descending))))
        // The pane shows only while something is gathered; its action is retained.
        .accessibilityCustomContent(Text(ProductText.render(ProductMessage(.gathered_action_accessible))),
            Text(gatheredAction.label))
    }

    private var resultsModeMenu: some View {
        Menu {
            ForEach(ResultsMode.allCases, id: \.self) { mode in
                Button {
                    model.setResultsMode(mode)
                } label: {
                    if model.resultsMode == mode {
                        Label(mode.label, systemImage: "checkmark")
                    } else {
                        Text(mode.label)
                    }
                }
                .accessibilityIdentifier(mode == .rankedItems ? "results.mode.ranked" : "results.mode.file-type")
            }
        } label: {
            HStack(spacing: 5) {
                Text(model.resultsMode.label)
                Image(systemName: "chevron.down")
                    .font(.caption2)
            }
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .accessibilityLabel(ProductText.render(ProductMessage(.results_title)))
        .accessibilityValue(model.resultsMode.label)
        .accessibilityIdentifier("results.mode")
    }

    private var gatherModeToggle: some View {
        Toggle(ProductText.render(ProductMessage(.gathered_mode)), isOn: $model.gatherModeEnabled)
            .toggleStyle(.button)
            .controlSize(.small)
            .disabled(!model.canToggleGatherMode)
            .modifier(PressedByReturn { model.gatherModeEnabled.toggle() })
            .help(ProductText.render(ProductMessage(.gathered_macos_mode_help)))
            .accessibilityIdentifier("gather.mode")
            .fixedSize()
    }

    @ViewBuilder
    private var resultModeContent: some View {
        if model.resultsMode == .rankedItems || !(types.graph?.selectedType.isEmpty ?? true) {
            rankedItemsTable
        } else {
            // A placeholder fills the pane as the types' table does, so the
            // window's content keeps filling the window.
            fileTypeResults.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var rankedItemsTable: some View {
        VStack(spacing: 0) {
            // The table and its empty-state overlay read the rows of one body,
            // built once for both.
            let shownRows = rows
            // Rendered once per body: the name column's heading, for its title
            // and its width, and the item menu's titles, for every row.
            let nameTitle = ProductText.render(ProductMessage(.results_mode))
            let nameWidth = NativeTableHeading.minimumWidth(nameTitle)
            let sizeWidth = NativeTableHeading.minimumWidth(model.metricLabel, values: ByteText.cachedWidthSamples(),
                sorts: true)
            let menu = ItemMenuTitles()
            if types.graph?.selectedType.isEmpty ?? true, model.aggregateExpansion.context != nil {
                HStack {
                    Text(ProductText.render(ProductMessage(.aggregate_page, arguments: [
                        "page": (model.aggregateExpansion.page + 1).formatted(),
                        "pages": model.aggregateExpansion.pages.formatted()])))
                    if model.aggregateExpansion.state == .loading {
                        Text(workspaceText("aggregate.loading"))
                    } else if model.aggregateExpansion.state == .failed {
                        Text(workspaceText("aggregate.failed"))
                    }
                    Spacer()
                    Button { model.setAggregatePage(model.aggregateExpansion.page - 1) } label: {
                        Image(systemName: "chevron.left")
                    }.disabled(model.aggregateExpansion.page == 0)
                        .accessibilityLabel(workspaceText("graph.page.previous"))
                        .accessibilityIdentifier("list.aggregate.previous")
                    Button { model.setAggregatePage(model.aggregateExpansion.page + 1) } label: {
                        Image(systemName: "chevron.right")
                    }.disabled(model.aggregateExpansion.page + 1 >= model.aggregateExpansion.pages)
                        .accessibilityLabel(workspaceText("graph.page.next"))
                        .accessibilityIdentifier("list.aggregate.next")
                    Button(ProductText.render(ProductMessage(.aggregate_close))) { model.closeMemberPage() }
                        .accessibilityIdentifier("list.aggregate.close")
                }.font(.caption).padding(8)
            }
            // The model-to-table mirror below writes `selection` directly, so
            // only the table's own input (pointer, keyboard, accessibility)
            // reaches selectFromTable and can Gather.
            Table(shownRows, selection: Binding(get: { selection }, set: selectFromTable), sortOrder: $sortOrder) {
                TableColumn(nameTitle) { row in
                    nameCell(row, menu: menu)
                }.width(min: nameWidth, ideal: nameWidth)
                TableColumn(model.metricLabel, value: \.bytes) { row in
                    Text(ByteText.format(row.bytes))
                        .monospacedDigit()
                        .frame(
                            maxWidth: .infinity,
                            maxHeight: .infinity,
                            alignment: .trailing
                        )
                        .background(rowHighlight(row))
                        .onHover { updateHover(row, hovering: $0) }
                        .help(rowHelp(row))
                        // Before the double-click, so it takes the whole cell too.
                        .contentShape(Rectangle())
                        .onTapGesture(count: 2) { openRow(row) }
                        .simultaneousGesture(TapGesture().onEnded { gatherClick(row) })
                }
                .width(min: sizeWidth, ideal: sizeWidth)
            }
            // Both columns at their minimums and one row under the heading (M12).
            .keepsTableNeed()
            .overlay {
                // Only a running scan is still discovering items; an ended
                // one shows its outcome in the status row.
                if shownRows.isEmpty, !model.scanHasEnded {
                    ContentUnavailableView(ProductText.render(ProductMessage(.results_discovering)), systemImage: "internaldrive")
                }
            }
            .background(ListMoveKeysMonitor { model.closeMemberPage() })
            .onChange(of: sortOrder) { _, descriptors in
                guard let descriptor = descriptors.first else { return }
                // A header click cannot reorder fixed-order rows: undo it.
                guard !fixedOrder else {
                    if descriptor.order != .reverse { sortOrder = [KeyPathComparator(\.bytes, order: .reverse)] }
                    return
                }
                model.setListSortAscending(descriptor.order == .forward)
            }
            .onChange(of: shownAscending, initial: true) { _, ascending in
                let order: SortOrder = ascending ? .forward : .reverse
                if sortOrder.first?.order != order {
                    sortOrder = [KeyPathComparator(\.bytes, order: order)]
                }
            }
            .onChange(of: types.state.version) { _, _ in
                selection = rowID(of: model.selectedNode)
            }
            // A member page's rows replace the list's, so the mirror follows.
            .onChange(of: model.memberPageItems) { _, _ in
                selection = rowID(of: model.selectedNode)
            }
            .onChange(of: model.memberPageGroup) { _, _ in
                selection = rowID(of: model.selectedNode)
            }
            .onChange(of: model.selectedNode, initial: true) { _, selectedNode in
                guard let selectedNode else {
                    selection = nil
                    return
                }
                selection = rowID(of: selectedNode)
            }
            let sortSummary = AppText.sortSummary(metric: model.metricLabel.lowercased(), ascending: shownAscending)
            // All its lines in the pane's need at the pane's width (M12).
            Text(sortSummary)
                .fixedSize(horizontal: false, vertical: true)
                .wrapsBetweenWords(sortSummary)
                .font(.caption2).foregroundStyle(.secondary)
                .padding(10)
        }
    }

    /// Command, the macOS form of Ctrl, is the Gather modifier; Shift is not (M1).
    private var gatherInput: Bool { model.gatherModeEnabled || NSEvent.modifierFlags.contains(.command) }

    /// A changed table selection: the table echoing the mirror's own value
    /// changes nothing, so it neither selects nor gathers again.
    private func selectFromTable(_ selected: RankedListRowID?) {
        guard selected != selection else { return }
        selection = selected
        // No list input clears the shared selection, but the native
        // single-selection table clears its selected row on a Command-click,
        // a Gather click that keeps its row selected (D2 decision), and on a
        // click on the empty space below the rows, which does nothing: the
        // mirror restores the shared selection.
        if selected == nil {
            DispatchQueue.main.async {
                selection = rowID(of: model.selectedNode)
            }
        }
        guard let selected, let row = tableRow(selected) else { return }
        // A Smaller Objects group selects and is never gathered (D5 decision).
        if let group = row.aggregate {
            model.selectedNode = group.id
            return
        }
        guard let item = row.item else { return }
        model.select(item, activate: false)
        // Keys move and select, never gather, in Gather mode or with Command
        // held too (D15 decision).
        if gatherInput, NSApp.currentEvent?.type != .keyDown { requestGather(item) }
    }

    /// A plain press on the selected row, anywhere on it, unselects it after
    /// the double-click interval. A Control-click opens the menu.
    private func deselectAfterPress(_ event: NSEvent) {
        guard event.clickCount == 1, !model.gatherModeEnabled,
              event.modifierFlags.isDisjoint(with: [.command, .control]),
              let node = model.selectedNode, let content = event.window?.contentView else { return }
        var view = content.hitTest(content.superview?.convert(event.locationInWindow, from: nil) ?? event.locationInWindow)
        while let current = view, !(current is NSTableView) { view = current.superview }
        guard let table = view as? NSTableView, ListMoveKeysMonitor.guards(table),
              table.selectedRow >= 0,
              table.row(at: table.convert(event.locationInWindow, from: nil)) == table.selectedRow else { return }
        pendingDeselect.start { [model] in
            if model.selectedNode == node { model.selectedNode = nil }
        }
    }

    /// A Gather click on the row already selected when the press began leaves
    /// the selection unchanged, so the row's own input requests its toggle; a
    /// click that changed the selection already did in selectFromTable. A
    /// multi-click's later presses are the row's double-click.
    private func gatherClick(_ row: RankedListTableRow) {
        guard gatherInput, !repeatPress, selectionAtPress == row.id, let item = row.item else { return }
        requestGather(item)
    }

    /// A Gather click has selected its row; the toggle follows after the
    /// double-click interval, which a double-click cancels (D1 decision,
    /// "Select now, toggle after"). A Gather click on another row first
    /// commits the pending toggle, as the charts and Windows do. The toggle
    /// keeps whatever is selected by then.
    private func requestGather(_ item: PresentedNode) {
        if let pendingGather {
            pendingGather.work.perform()
            pendingGather.work.cancel() // Skips the scheduled run.
        }
        guard model.canGather(item) else { return }
        // Bound now, run after the double-click interval.
        let toggle = model.bindGather(at: item.id)
        let work = DispatchWorkItem {
            pendingGather = nil
            _ = toggle()
        }
        pendingGather = (item.id, work)
        DispatchQueue.main.asyncAfter(deadline: .now() + NSEvent.doubleClickInterval, execute: work)
    }

    /// Cancels the pending toggle, or only `id`'s when given.
    private func cancelPendingGather(_ id: NodeID? = nil) {
        guard let pendingGather, id == nil || id == pendingGather.id else { return }
        pendingGather.work.cancel()
        self.pendingGather = nil
    }

    /// A double-click opens the row's item, with Gather input too, and leaves
    /// its gathered state unchanged by cancelling the toggle its first click
    /// left pending. A Smaller Objects row
    /// opens its member page (D6).
    private func openRow(_ row: RankedListTableRow) {
        if let group = row.aggregate {
            model.selectedNode = group.id
            model.openMemberPage(group.id)
            return
        }
        guard let item = row.item else { return }
        cancelPendingGather(item.id)
        model.select(item, activate: true)
    }

    @ViewBuilder
    private var fileTypeResults: some View {
        switch model.fileTypeState {
        case .ready:
            FileTypeResultsTable(model: model,
                typeTitle: ProductText.render(ProductMessage(.file_type_column_type)),
                percentageTitle: ProductText.render(ProductMessage(.file_type_column_percentage)),
                metricTitle: model.metricLabel)
        case .computing:
            ContentUnavailableView {
                Label(ProductText.render(ProductMessage(.file_type_computing_title)), systemImage: "hourglass")
            } description: {
                Text(ProductText.render(ProductMessage(.file_type_computing_description)))
            }
            .accessibilityIdentifier("file-type.computing")
        case .empty:
            ContentUnavailableView(ProductText.render(ProductMessage(.file_type_empty_title)), systemImage: "doc")
                .accessibilityIdentifier("file-type.empty")
        case .unavailable:
            ContentUnavailableView(
                ProductText.render(ProductMessage(.file_type_unavailable_title)),
                systemImage: "exclamationmark.triangle"
            )
            .accessibilityIdentifier("file-type.unavailable")
        case let .failed(message):
            ContentUnavailableView {
                Label(ProductText.render(ProductMessage(.file_type_unavailable_title)), systemImage: "exclamationmark.triangle")
            } description: {
                Text(message)
            }
            .accessibilityIdentifier("file-type.failed")
        case .idle:
            ContentUnavailableView {
                Label(ProductText.render(ProductMessage(.results_mode_file_type)), systemImage: "doc.text.magnifyingglass")
            } description: {
                Text(ProductText.render(ProductMessage(.file_type_waiting_description)))
            }
            .accessibilityIdentifier("file-type.waiting")
        }
    }

    /// The item menu's titles, rendered once per body for all its rows.
    private struct ItemMenuTitles {
        let openView = ProductText.render(ProductMessage(.navigation_open_view))
        let open = ProductText.render(ProductMessage(.open_label))
        let quickLook = ProductText.render(ProductMessage(.inspection_quick_look))
        let reveal = ProductText.render(ProductMessage(.inspection_reveal_in_finder))
        let expand = ProductText.render(ProductMessage(.aggregate_expand))
        let collapse = ProductText.render(ProductMessage(.aggregate_collapse))
        let gather = GatherMenuEntry.title(gathered: false, inGatheredSubtree: false)
    }

    @ViewBuilder
    private func nameCell(_ row: RankedListTableRow, menu titles: ItemMenuTitles) -> some View {
        if let aggregate = row.aggregate {
            // A click selects the group and a double-click opens its member
            // page, as on GTK and KDE (D6).
            HStack(spacing: 8) {
                Image(systemName: "square.stack.3d.up.fill").foregroundStyle(.blue)
                VStack(alignment: .leading, spacing: 2) {
                    Text(AppText.smallerItems(in: model.focusedName)).lineLimit(1)
                        .foregroundStyle(primaryNameColor(for: aggregate.id))
                    Text(AppText.itemCount(aggregate.memberCount))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .frame(
                maxWidth: .infinity,
                maxHeight: .infinity,
                alignment: .leading
            )
            .background(rowHighlight(row))
            .onHover { updateHover(row, hovering: $0) }
            .help(rowHelp(row))
            // The whole row's width takes its click and double-click: a gesture
            // added before the shape hit-tests only the drawn icon and text, and
            // this row draws no hover fill behind them.
            .contentShape(Rectangle())
            .onTapGesture(count: 2) { openRow(row) }
            // A right-click or Control-click selects the group, never clearing
            // the selection, before its menu opens (D6).
            .background(ContextClickMonitor { model.selectedNode = aggregate.id })
            .contextMenu {
                // Expand, or Collapse when its page is open, first; the item
                // entries follow, disabled (D4 and D6 decisions).
                let collapses = model.memberPageGroup == aggregate.id
                Button(collapses ? titles.collapse : titles.expand) {
                    model.toggleMemberPage(aggregate.id)
                }
                .accessibilityIdentifier(collapses ? "results.menu.collapse" : "results.menu.expand")
                Button(titles.openView) {}.disabled(true)
                Button(titles.open) {}.disabled(true)
                Button(titles.quickLook) {}.disabled(true)
                Button(titles.reveal) {}.disabled(true)
                Divider()
                Button(titles.gather) {}.disabled(true)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel(AppText.smallerObjectsAccessibilityLabel(
                count: aggregate.memberCount,
                bytes: ByteText.format(aggregate.bytes)
            ))
            .accessibilityHint(ProductText.render(ProductMessage(.aggregate_expand_help)))
            // Selecting the row is its press; this action opens its page.
            .accessibilityAction(named: Text(titles.expand)) {
                openRow(row)
            }
            .accessibilityIdentifier("list.aggregate.\(aggregate.id.rawValue)")
        } else if let item = row.item {
            HStack(spacing: 10) {
                if model.isGathered(item.id) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                        .accessibilityHidden(true)
                }
                Image(systemName: symbol(item.kind))
                    .foregroundStyle(item.incomplete ? .orange : .secondary)
                    .frame(width: 18)
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.name).lineLimit(1)
                        .foregroundStyle(primaryNameColor(for: item.id))
                    Text(item.relativeParentPath.isEmpty
                         ? (item.depth > 1
                            ? AppText.depth(item.depth)
                            : ProductText.render(ProductMessage(.gathered_top_level)))
                         : item.relativeParentPath)
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .frame(
                maxWidth: .infinity,
                maxHeight: .infinity,
                alignment: .leading
            )
            .background(rowHighlight(row))
            .onHover { updateHover(row, hovering: $0) }
            .help(rowHelp(row))
            .contentShape(Rectangle()) // The whole row's width takes its click and double-click.
            .onTapGesture(count: 2) { openRow(row) }
            .simultaneousGesture(TapGesture().onEnded { gatherClick(row) })
            // A right-click or Control-click selects the row, never clearing
            // the selection or gathering, before its menu opens (D3 decision).
            .background(ContextClickMonitor { model.select(item, activate: false) })
            .contextMenu {
                // The item menu's entries and order (D4 decision), as the charts'.
                // The row's own node, not a search for it per row.
                Button(titles.openView) { model.openView(at: item.id) }
                    .disabled(!model.canOpenView(item))
                Button(titles.open) { model.openInApplication(at: item.id) }
                    .accessibilityIdentifier("results.menu.open")
                Button(titles.quickLook) { model.selectedNode = item.id; model.quickLookSelection() }
                Button(titles.reveal) { model.selectedNode = item.id; model.revealSelection() }
                Divider()
                Button(GatherMenuEntry.title(gathered: model.isGathered(item.id),
                                             inGatheredSubtree: model.isInGatheredSubtree(item.id))) {
                    model.toggleGather(item)
                }
                .disabled(!model.canGather(item))
                .accessibilityIdentifier("results.menu.gather")
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel(rowAccessibilityLabel(item))
            .accessibilityIdentifier("list.row.\(item.id.rawValue)")
            .accessibilityCustomContent(Text(model.metricLabel), Text(ByteText.exact(item.bytes)))
        }
    }

    private func primaryNameColor(for id: NodeID) -> Color {
        let grouped = types.graphNode(id.rawValue).map { SunburstStyle(branch: $0.branch, depth: $0.depth) }
        guard let style = grouped ?? segmentStyles[id] else { return .primary }
        return SunburstPalette.textColor(
            branch: style.branch,
            depth: style.depth,
            colorScheme: colorScheme
        )
    }

    /// The row fills, held rather than made per cell per body.
    private static let gatheredFill = (dark: Color.green.opacity(0.30), light: Color.green.opacity(0.26))
    private static let includedFill = (dark: Color(red: 0.03, green: 0.34, blue: 0.12).opacity(0.34),
                                       light: Color(red: 0.03, green: 0.34, blue: 0.12).opacity(0.30))
    private static let hoverFill = (hovered: Color.accentColor.opacity(0.20), other: Color.accentColor.opacity(0))

    private func rowHighlight(_ row: RankedListTableRow) -> some View {
        Rectangle()
            .fill(
                row.item.map { item in
                    if model.isGathered(item.id) {
                        return colorScheme == .dark ? Self.gatheredFill.dark : Self.gatheredFill.light
                    }
                    if model.isInGatheredSubtree(item.id) {
                        return colorScheme == .dark ? Self.includedFill.dark : Self.includedFill.light
                    }
                    return hoveredNode == hoverID(row) ? Self.hoverFill.hovered : Self.hoverFill.other
                } ?? .clear
            )
            .padding(.horizontal, -8)
    }

    /// An item row's spoken name and size, then its Gathered or Included
    /// status. The status joins the label, not the value: the combined row
    /// resolves to a role without a value, so its value never reached
    /// VoiceOver or XCUITest.
    private func rowAccessibilityLabel(_ item: PresentedNode) -> String {
        let label = AppText.itemAccessibilityLabel(name: item.name, bytes: ByteText.format(item.bytes))
        let status: ProductMessage
        if model.isGathered(item.id) {
            status = ProductMessage(.gathered_item_status)
        } else if model.isInGatheredSubtree(item.id) {
            status = ProductMessage(.gathered_included)
        } else {
            return label
        }
        return ProductText.render(ProductMessage(.list_join, arguments: ["first": label], messages: ["second": status]))
    }

    private func updateHover(_ row: RankedListTableRow, hovering: Bool) {
        let id = hoverID(row)
        if hovering {
            hoveredNode = id
        } else if hoveredNode == id {
            hoveredNode = nil
        }
    }

    private func hoverID(_ row: RankedListTableRow) -> NodeID? {
        row.aggregate?.id ?? row.item?.id
    }

    /// A row's hover text: its name and full path; a Smaller Objects row says
    /// it has no path (D14 decision).
    private func rowHelp(_ row: RankedListTableRow) -> String {
        guard let item = row.item else {
            return AppText.smallerItems(in: model.focusedName) + "\n" + workspaceText("workspace.detail-aggregate")
        }
        return item.name + "\n" + model.displayPath(belowFocus: [item.relativeParentPath, item.name])
    }

    private func symbol(_ kind: NodeKind) -> String {
        switch kind {
        case .directory: "folder.fill"
        case .packageDirectory: "shippingbox.fill"
        case .regularFile: "doc.fill"
        case .symbolicLink: "link"
        case .other: "questionmark.square"
        }
    }
}

/// Native presentation widths only; the retained model continues to own rows and selection.
struct FileTypeResultsTable: View {
    @ObservedObject var model: ScanViewModel
    let typeTitle: String
    let percentageTitle: String
    let metricTitle: String
    /// The list's keyboard focus: arrows, Home, End, Page Up and Page Down
    /// move and select the type, Space acts as a click, and Return's Open
    /// Selection opens its group page (D12 and D15 decisions).
    @FocusState private var listFocused: Bool
    @Environment(\.windowKeyFocus) private var keyFocus
    /// The rows' visible height and a row's height with its divider,
    /// measured from the first row, for Page Up and Page Down.
    @State private var listHeight: CGFloat = 0
    @State private var rowHeight: CGFloat = 0

    /// The columns' spacing and the rows' side padding.
    private static let spacing: CGFloat = 12

    /// Each column's heading whole, and the numbers' widest values (M12).
    private var widths: (type: CGFloat, percentage: CGFloat, metric: CGFloat, total: CGFloat) {
        let type = NativeTableHeading.minimumWidth(typeTitle)
        let percentage = NativeTableHeading.minimumWidth(percentageTitle, values: [FileTypeText.percentage(1, total: 1)])
        let metric = NativeTableHeading.minimumWidth(metricTitle, values: ByteText.cachedWidthSamples())
        return (type, percentage, metric, type + percentage + metric + 4 * Self.spacing)
    }

    var body: some View {
        let widths = widths
        GeometryReader { viewport in
            ScrollView(.horizontal) {
                VStack(spacing: 0) {
                    HStack(spacing: 12) {
                        Text(typeTitle)
                            .lineLimit(1)
                            .help(typeTitle)
                            .frame(minWidth: widths.type, maxWidth: .infinity, alignment: .leading)
                        Text(percentageTitle)
                            .lineLimit(1)
                            .help(percentageTitle)
                            .frame(width: widths.percentage, alignment: .trailing)
                        Text(metricTitle)
                            .lineLimit(1)
                            .help(metricTitle)
                            .frame(width: widths.metric, alignment: .trailing)
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)

                    Divider()

                    ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(model.fileTypeRows, id: \.type) { row in
                                VStack(spacing: 0) {
                                Button {
                                    listFocused = true
                                    model.selectFileType(row.type)
                                } label: {
                                    HStack(spacing: 12) {
                                        Text(row.type)
                                            .lineLimit(1)
                                            .frame(minWidth: widths.type, maxWidth: .infinity, alignment: .leading)
                                        Text(FileTypeText.percentage(
                                            row.allocatedBytes,
                                            total: model.fileTypeTotalAllocatedBytes
                                        ))
                                        .monospacedDigit()
                                        .frame(width: widths.percentage, alignment: .trailing)
                                        Text(ByteText.format(row.allocatedBytes))
                                            .monospacedDigit()
                                            .frame(width: widths.metric, alignment: .trailing)
                                    }
                                    .contentShape(Rectangle())
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 7)
                                    .background(alignment: .leading) {
                                        if model.selectedFileType == row.type {
                                            Rectangle()
                                                .fill(Color.accentColor)
                                                .frame(width: 3)
                                        }
                                    }
                                    .background(
                                        model.selectedFileType == row.type
                                            ? Color.accentColor.opacity(0.12)
                                            : Color.clear
                                    )
                                }
                                .buttonStyle(.plain)
                                // On the row, so accessibility reads it once; on the
                                // label each text carried it and the row joined them.
                                .help(WorkspaceTypeIcons.shared.description(row.type))
                                // Each click selects; the second also opens the group page.
                                .simultaneousGesture(TapGesture(count: 2).onEnded {
                                    model.openFileTypePage(row.type)
                                })
                                .accessibilityLabel(FileTypeText.accessibilityLabel(
                                    row: row,
                                    total: model.fileTypeTotalAllocatedBytes
                                ))
                                .accessibilityValue(
                                    model.selectedFileType == row.type ? ProductText.render(ProductMessage(.selection_selected)) : ""
                                )
                                .accessibilityIdentifier("file-type.row.\(row.type)")
                                .accessibilityCustomContent(Text(metricTitle), Text(ByteText.exact(row.allocatedBytes)))
                                Divider()
                                }
                                .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { height in
                                    if row.type == model.fileTypeRows.first?.type, rowHeight != height { rowHeight = height }
                                }
                            }
                        }
                    }
                    .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { listHeight = $0 }
                    .focusable()
                    .focused($listFocused)
                    .onKeyPress(keys: [.upArrow, .downArrow, .home, .end, .pageUp, .pageDown, .space, .return]) { press in
                        guard press.modifiers.isDisjoint(with: [.command, .control, .option]) else { return .ignored }
                        // Return normally reaches the menu's Open Selection
                        // first; this covers it reaching the list instead.
                        if press.key == .return {
                            guard model.canActivateSelection(focus: keyFocus) else { return .ignored }
                            model.activateSelection(focus: keyFocus)
                            return .handled
                        }
                        // A page is the rows in view, less one, as in the
                        // native lists (ListMoveKeys). simplified: the rows
                        // in view are the list's height over the first row's,
                        // rounded up, as when a row starts at the top; rows
                        // of other heights, or a list scrolled part way into
                        // a row, page one row more or less. Upgrade: count
                        // the rows the visible area meets.
                        let page = rowHeight > 0 ? max(1, Int((listHeight / rowHeight).rounded(.up)) - 1) : 1
                        guard let type = target(for: press.key, page: page) else { return .ignored }
                        model.selectFileType(type)
                        proxy.scrollTo(type)
                        return .handled
                    }
                    .onChange(of: listFocused) { _, focused in keyFocus?.fileTypeListFocused = focused }
                    .onDisappear { keyFocus?.fileTypeListFocused = false }
                    }
                }
                .frame(width: max(viewport.size.width, widths.total))
            }
        }
        // The columns whole, the heading and one row (M12).
        .needing(VStack(spacing: 0) {
            OneLine().font(.caption).padding(.vertical, 6)
            Divider()
            OneLine().padding(.vertical, 7)
        }.frame(width: widths.total))
    }

    /// The type a list key selects: Up and Down by one, Home and End at the
    /// ends, Page Up and Page Down by `page`, Space the current type.
    private func target(for key: KeyEquivalent, page: Int) -> String? {
        // The rows themselves, not an interim array of their types.
        let rows = model.fileTypeRows
        guard !rows.isEmpty else { return nil }
        let current = model.selectedFileType.flatMap { type in rows.firstIndex { $0.type == type } }
        let index: Int? = switch key {
        case .upArrow: current.map { max(0, $0 - 1) } ?? 0
        case .downArrow: current.map { min(rows.count - 1, $0 + 1) } ?? 0
        case .home: 0
        case .end: rows.count - 1
        case .pageUp: max(0, (current ?? 0) - page)
        case .pageDown: min(rows.count - 1, (current ?? -1) + page)
        case .space: current
        default: nil
        }
        return index.map { rows[$0].type }
    }
}

private struct GatheredFilesPane: View {
    @ObservedObject var model: ScanViewModel
    @Binding var selectedAction: GatheredFileAction
    @State private var currentRow: NodeID?
    /// The list's keyboard focus, which turns Open Selection and Quick Look off.
    @FocusState private var listFocused: Bool
    @Environment(\.windowKeyFocus) private var keyFocus

    var body: some View {
        VStack(spacing: 0) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    heading
                    Spacer()
                    staleStatus
                    controls
                }
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 8) {
                        heading
                        Spacer(minLength: 0)
                        staleStatus
                    }
                    HStack(spacing: 8) {
                        controls
                        Spacer(minLength: 0)
                    }
                }
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        heading
                        Spacer(minLength: 0)
                        staleStatus
                    }
                    actionMenu
                    HStack(spacing: 8) {
                        operationControls
                        Spacer(minLength: 0)
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 4)

            Divider()

            // A native single selection: a click or the arrows make a row
            // current, and Delete removes it outside a Gather run (D17 decision).
            // Rendered once per body for every row, not per row.
            let topLevel = ProductText.render(ProductMessage(.gathered_top_level))
            let removeHelp = ProductText.render(ProductMessage(.gathered_remove))
            List(selection: $currentRow) {
                ForEach(model.gatheredFiles) { file in
                    HStack(spacing: 9) {
                        Image(systemName: file.isDirectory ? "folder.fill" : "doc.fill")
                            .foregroundStyle(.secondary)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(file.name)
                                .lineLimit(1)
                            Text(file.relativeParentPath.isEmpty ? topLevel : file.relativeParentPath)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer()
                        Text(ByteText.format(file.bytes))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                        if let disposition = model.gatheredOperationDisposition(for: file.id) {
                            Label {
                                Text(dispositionLabel(disposition))
                            } icon: {
                                Image(systemName: dispositionSymbol(disposition))
                            }
                            .font(.caption)
                            .foregroundStyle(dispositionColor(disposition))
                            .accessibilityValue(dispositionDetail(disposition))
                            .accessibilityIdentifier(
                                "gather.outcome.\(file.id.rawValue)"
                            )
                        }
                        Button {
                            model.removeGatheredFile(file.id)
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                        }
                        .buttonStyle(.borderless)
                        .disabled(isRunning)
                        // Out of Keyboard navigation's focus loop: Space on
                        // the focused list pressed the current row's button
                        // and removed the row (GLK.space); Delete
                        // removes the current row.
                        .focusable(false)
                        .help(removeHelp)
                        .accessibilityLabel(ProductText.render(ProductMessage(.gathered_remove_accessible,
                            arguments: ["name": file.name])))
                        .accessibilityIdentifier("gather.remove.\(file.id.rawValue)")
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Self.rowFill)
                    .help(rowHelp(file, topLevel: topLevel))
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("gather.row.\(file.id.rawValue)")
                    .listRowInsets(EdgeInsets())
                }
            }
            .listStyle(.plain)
            // One row at least: its icon, name and place, size and remove
            // button, with the row's padding (M12).
            .needing(HStack(spacing: 9) {
                Image(systemName: "doc.fill")
                VStack(alignment: .leading, spacing: 2) {
                    OneLine()
                    OneLine().font(.caption)
                }
                WidestSize().font(.caption.monospacedDigit())
                Image(systemName: "xmark.circle.fill")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6))
            .focused($listFocused)
            .onChange(of: listFocused) { _, focused in keyFocus?.gatheredListFocused = focused }
            .onDisappear { keyFocus?.gatheredListFocused = false }
            .onDeleteCommand {
                guard let currentRow, model.gatheredFiles.contains(where: { $0.id == currentRow }) else { return }
                model.removeGatheredFile(currentRow)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("gather.pane")
    }

    private var heading: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(ProductText.render(ProductMessage(.gathered_title)))
                .font(.headline)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("gather.heading")
            Text(AppText.itemCount(model.gatheredFiles.count))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("gather.count")
        }
    }

    @ViewBuilder
    private var staleStatus: some View {
        if model.snapshotIsStale {
            Label(ProductText.render(ProductMessage(.status_stale)), systemImage: "clock.badge.exclamationmark")
                .font(.caption)
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
                .help(model.staleStatusHelp)
                .accessibilityIdentifier("gather.stale")
        }
    }

    @ViewBuilder
    private var controls: some View {
        actionMenu
        operationControls
    }

    private var actionMenu: some View {
        Menu {
            ForEach(GatheredFileAction.allCases, id: \.self) { action in
                Button {
                    selectedAction = action
                } label: {
                    if selectedAction == action {
                        Label(action.label, systemImage: "checkmark")
                    } else {
                        Text(action.label)
                    }
                }
                .accessibilityIdentifier("gather.action.\(action.accessibilityKey)")
            }
        } label: {
            HStack(spacing: 5) {
                Text(selectedAction.label)
                Image(systemName: "chevron.down")
                    .font(.caption2)
            }
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .accessibilityLabel(ProductText.render(ProductMessage(.gathered_action_accessible)))
        .accessibilityIdentifier("gather.action")
    }

    @ViewBuilder
    private var operationControls: some View {
        switch model.gatheredOperationState {
        case let .running(completed, total):
            ProgressView(value: Double(completed), total: Double(max(total, 1)))
                .frame(width: 72)
                .accessibilityLabel(ProductText.render(ProductMessage(.gathered_progress_accessible)))
                .accessibilityValue(AppText.gatheredProgress(completed: completed, total: total))
                .accessibilityIdentifier("gather.progress")
            Button(ProductText.render(ProductMessage(.gathered_cancel))) { model.cancelGatheredOperation() }
                .fixedSize()
                .accessibilityIdentifier("gather.cancel")
        case .idle, .finished:
            Button(ProductText.render(ProductMessage(.gathered_run))) {
                model.runGatheredOperation(selectedAction)
            }
            .fixedSize()
            .disabled(!model.canRunGatheredOperation)
            .help(runHelp)
            .accessibilityIdentifier("gather.run")
        }

        Button(ProductText.render(ProductMessage(.gathered_clear))) { model.clearGatheredFiles() }
            .fixedSize()
            .disabled(isRunning)
            .accessibilityIdentifier("gather.clear")
    }

    private var isRunning: Bool {
        if case .running = model.gatheredOperationState { return true }
        return false
    }

    private var runHelp: String {
        if model.snapshotIsStale {
            return ProductText.render(ProductMessage(.gathered_stale))
        }
        return ProductText.render(ProductMessage(.gathered_run_help))
    }

    private func dispositionLabel(_ disposition: GatheredFileOperationDisposition) -> String {
        switch disposition {
        case .succeeded: ProductText.render(ProductMessage(.gathered_status_done))
        case .partiallySucceeded: ProductText.render(ProductMessage(.gathered_status_partial))
        case .skipped: ProductText.render(ProductMessage(.gathered_status_skipped))
        case .failed: ProductText.render(ProductMessage(.gathered_status_failed))
        case .cancelled: ProductText.render(ProductMessage(.operation_cancelled))
        }
    }

    private func dispositionSymbol(_ disposition: GatheredFileOperationDisposition) -> String {
        switch disposition {
        case .succeeded: "checkmark.circle.fill"
        case .partiallySucceeded: "exclamationmark.circle.fill"
        case .skipped: "forward.end.circle"
        case .failed: "exclamationmark.triangle.fill"
        case .cancelled: "xmark.circle"
        }
    }

    private func dispositionColor(_ disposition: GatheredFileOperationDisposition) -> Color {
        switch disposition {
        case .succeeded: .green
        case .partiallySucceeded: .orange
        case .skipped, .cancelled: .secondary
        case .failed: .red
        }
    }

    /// The rows' fill, held rather than made per row per body.
    private static let rowFill = Color.green.opacity(0.08)

    /// A row's hover text: name, size, location and its last outcome.
    /// `topLevel` is the body's rendered top-level location.
    private func rowHelp(_ file: GatheredFile, topLevel: String) -> String {
        let summary = ProductText.render(ProductMessage(.gathered_row, arguments: ["name": file.name,
            "size": ByteText.format(file.bytes),
            "path": file.relativeParentPath.isEmpty ? topLevel : file.relativeParentPath]))
        guard let disposition = model.gatheredOperationDisposition(for: file.id) else { return summary }
        return summary + "\n" + ProductText.render(ProductMessage(.gathered_outcome, arguments: [
            "status": dispositionLabel(disposition), "message": dispositionDetail(disposition)]))
    }

    private func dispositionDetail(_ disposition: GatheredFileOperationDisposition) -> String {
        switch disposition {
        case .succeeded:
            ProductText.render(ProductMessage(.gathered_completed_detail))
        case let .partiallySucceeded(reason), let .skipped(reason), let .failed(reason):
            reason
        case .cancelled:
            ProductText.render(ProductMessage(.gathered_cancelled_detail))
        }
    }
}

struct SunburstSegment: Identifiable, Hashable, Sendable {
    let node: PresentedNode
    let start: Angle
    let end: Angle
    let innerFraction: CGFloat
    let outerFraction: CGFloat
    let branch: Int
    var aggregateMemberCount = 0
    var id: NodeID { node.id }
}

/// Geometry-neutral input shared by hierarchy renderers. `branch` is a stable
/// color-family index within one presentation revision; `ancestry` includes the
/// focused root and this item so renderers do not need to reconstruct parents.
struct VisualizationItem: Identifiable, Hashable, Sendable {
    let node: PresentedNode
    let branch: Int
    let ancestry: [NodeID]
    var aggregateMemberCount = 0

    var id: NodeID { node.id }
    var parent: NodeID? { node.parent }
    var weight: UInt64 { node.bytes }
}

/// Keeps the overview useful without letting deep directory chains turn every
/// ring into a hairline. Five levels are retained whenever present. Deeper
/// levels are added while at least one node at that level still occupies half
/// a percent of the focused root, up to the ring-density limit.
enum SunburstDepthPolicy {
    static func maximumDepth(in items: [VisualizationItem]) -> Int {
        DiskitProductCore.SunburstDepthPolicy.maximumDepth(in: items.map(\.sharedTreemapItem))
    }
}

/// Native values retain filesystem metadata; depth decisions come from shared policy.
enum VisualizationDepthProjection {
    static func make(items: [VisualizationItem], maximumDepth: Int) -> [VisualizationItem] {
        var originals: [NodeID: VisualizationItem] = [:]
        return make(items: items, shared: items.map(\.sharedTreemapItem), maximumDepth: maximumDepth,
            originals: &originals)
    }

    /// `shared` is `items` as shared items, made once by the caller, and
    /// `originals` the caller's held item lookup, filled here and emptied
    /// again, keeping its capacity.
    static func make(items: [VisualizationItem], shared: [DiskitProductCore.VisualizationItem], maximumDepth: Int,
                     originals: inout [NodeID: VisualizationItem]) -> [VisualizationItem] {
        originals.refill(uniqueKeysWithValues: items.lazy.map { ($0.id, $0) })
        defer { originals.removeAll(keepingCapacity: true) }
        return DiskitProductCore.VisualizationDepthProjection.make(
            items: shared, maximumDepth: maximumDepth).compactMap { shared in
                guard let original = originals[shared.id] else { return nil }
                var node = original.node
                node.hasHiddenDescendants = shared.node.hasHiddenDescendants
                node.hiddenDescendantDepth = shared.node.hiddenDescendantDepth
                return VisualizationItem(node: node, branch: shared.branch,
                    ancestry: shared.ancestry, aggregateMemberCount: shared.aggregateMemberCount)
            }
    }
}

struct TreemapBlock: Identifiable, Hashable, Sendable {
    let item: VisualizationItem
    let rect: CGRect
    let isIndividuallyInteractive: Bool
    let colorBranch: Int

    var id: NodeID { item.id }
}

struct TreemapContainer: Identifiable, Hashable, Sendable {
    let id: NodeID
    let name: String
    let rect: CGRect
    let depth: Int
}

struct TreemapLayoutResult: Hashable, Sendable {
    let shared: DiskitProductCore.TreemapLayoutResult
    let revision: Revision
    let viewport: CGRect
    let blocks: [TreemapBlock]
    let containers: [TreemapContainer]
}

/// An observable object only so that a view holds it as a state object; it
/// publishes nothing.
@MainActor
final class TreemapLayoutCache: ObservableObject {
    private struct Key: Equatable {
        let revision: Revision
        let focusedNode: NodeID
        let items: [VisualizationItem]
        let viewport: CGRect
        let minimumBlockSize: CGFloat
        let locale: Locale
        let font: NSFont
    }

    private var cachedKey: Key?
    private var cachedResult: TreemapLayoutResult?
    private var measurements: [TreemapLabelMeasurement] = []
    private(set) var missCount = 0
    private(set) var workspace: TreemapWorkspaceGeometry?
    private(set) var labels: [TreemapWorkspaceLabel] = []
    private(set) var labelText: [NodeID: String] = [:]
    /// The detail targets of one layout and excluded root: a miss
    /// or another root builds them again.
    private var detailTargetsKey: (miss: Int, excluded: UInt32?)?
    private var cachedDetailTargets: [NodeID] = []
    /// The hover highlight of one layout and hovered item: a miss
    /// or another hovered item builds it again.
    private var highlightKey: (miss: Int, hovered: NodeID?)?
    private var cachedHighlight: Set<NodeID> = []
    /// `TreemapLayout.make`'s item lookup, held across misses and emptied
    /// after each.
    private var originals: [NodeID: VisualizationItem] = [:]
    /// A miss's sizes by byte count, held across misses and emptied after
    /// each.
    private var formattedBytes: [UInt64: String] = [:]
    /// The labels' IDs of the last miss, refilled in their kept capacity at
    /// each.
    private var labelIDs: Set<NodeID> = []
    /// The items', blocks' and containers' positions by ID in the last layout,
    /// the first of each ID, refilled in their kept capacity when first asked
    /// for after a miss.
    private var indexMiss: Int?
    private var itemIndex: [NodeID: Int] = [:]
    private var blockIndex: [NodeID: Int] = [:]
    private var containerIndex: [NodeID: Int] = [:]
    /// The individually interactive blocks of one layout.
    private var interactiveMiss: Int?
    private var cachedInteractive: [TreemapBlock] = []
    /// The hover's presentation of one layout and hovered item.
    private var hoverKey: (miss: Int, hovered: NodeID?)?
    private var cachedHover: TreemapHoverPresentation?
    /// One label font for measuring and drawing, held, not made on each read.
    /// The class is main-actor isolated because `NSFont` isn't `Sendable`.
    static let labelFont = NSFont.systemFont(ofSize: 11)
    static let labelTextFont = Font(labelFont)
    private static var labelledTileNeeds: [String: CGSize] = [:]

    /// The map's smallest presentation (M12): one tile that takes a label of
    /// the widest size text as `labels` places one (measured as below, 4 pt
    /// inside its tile), in the viewport the map lays out (18 pt inside the
    /// map, rounded down to whole 4 pt buckets).
    static func labelledTileNeed(locale: Locale) -> CGSize {
        if let need = labelledTileNeeds[locale.identifier] { return need }
        let attributes: [NSAttributedString.Key: Any] = [.font: labelFont]
        var label = CGSize.zero
        for text in ByteText.cachedWidthSamples(locale: locale) {
            let size = (text as NSString).size(withAttributes: attributes)
            label = CGSize(width: max(label.width, ceil(size.width) + 8), height: max(label.height, ceil(size.height) + 4))
        }
        func side(_ label: CGFloat) -> CGFloat { ceil((label + 8) / 4) * 4 + 2 * 18 }
        let need = CGSize(width: side(label.width), height: side(label.height))
        labelledTileNeeds[locale.identifier] = need
        return need
    }

    func layout(
        items: [VisualizationItem],
        in viewport: CGRect,
        minimumBlockSize: CGFloat,
        revision: Revision,
        focusedNode: NodeID,
        viewportBucket: CGFloat = 4,
        locale: Locale = .current
    ) -> TreemapLayoutResult {
        let bucketedViewport = Self.bucket(viewport, by: viewportBucket)
        let key = Key(
            revision: revision,
            focusedNode: focusedNode,
            items: items,
            viewport: bucketedViewport,
            minimumBlockSize: minimumBlockSize,
            locale: locale,
            font: Self.labelFont
        )
        if key == cachedKey, let cachedResult {
            return cachedResult
        }
        let result = TreemapLayout.make(
            items: items,
            in: bucketedViewport,
            minimumBlockSize: minimumBlockSize,
            revision: revision,
            originals: &originals
        )
        workspace = items.first(where: { $0.node.depth == 0 }).map {
            TreemapWorkspaceGeometry(result: result.shared, root: $0.sharedTreemapItem)
        }
        // Typography depends on content, locale and font, not viewport or revision.
        // Retain one projection's measurements; replace it completely on content change.
        defer { formattedBytes.removeAll(keepingCapacity: true) }
        func text(for item: VisualizationItem) -> String {
            let size: String
            if let cached = formattedBytes[item.weight] { size = cached }
            else {
                size = ByteText.format(item.weight, locale: locale)
                formattedBytes[item.weight] = size
            }
            return ProductText.render(ProductMessage(.chart_item_label, arguments: ["name": item.node.name, "size": size]))
        }
        // A miss that measures keeps each item's text for `labelText`, so no
        // label is formatted twice, and builds the font attributes once.
        var measuredText: [String] = []
        if cachedKey?.items != items || cachedKey?.locale != locale || cachedKey?.font != key.font {
            let attributes: [NSAttributedString.Key: Any] = [.font: key.font]
            measuredText = items.map(text(for:))
            measurements = zip(items, measuredText).map { item, text in
                let size = (text as NSString).size(withAttributes: attributes)
                return TreemapLabelMeasurement(id: item.id, width: ceil(size.width) + 8, height: ceil(size.height) + 4)
            }
        }
        labels = workspace?.labels(measurements: measurements) ?? []
        labelIDs.removeAll(keepingCapacity: true)
        labelIDs.formUnion(labels.lazy.map(\.id))
        // Filled in place, with no interim index or pair arrays.
        var labelled: [NodeID: String] = [:]
        labelled.reserveCapacity(labelIDs.count)
        for index in items.indices where labelIDs.contains(items[index].id) {
            let id = items[index].id
            guard labelled.updateValue(measuredText.isEmpty ? text(for: items[index]) : measuredText[index],
                forKey: id) == nil else { preconditionFailure("Duplicate values for key: '\(id)'") }
        }
        labelText = labelled
        cachedKey = key
        cachedResult = result
        missCount += 1
        return result
    }

    /// The map overlay's detail targets, the chart keys' stops: the labelled
    /// items less the file-type graph's root, then the other blocks of the last
    /// layout. Built once per layout miss and root, not per body.
    func detailTargets(excluding root: UInt32?) -> [NodeID] {
        if let detailTargetsKey, detailTargetsKey.miss == missCount, detailTargetsKey.excluded == root {
            return cachedDetailTargets
        }
        let blocks = cachedResult?.blocks ?? []
        var targets: [NodeID] = []
        targets.reserveCapacity(labels.count + blocks.count)
        for label in labels where label.id.rawValue != root { targets.append(label.id) }
        // The miss's label IDs, not a search of the labels per block.
        for block in blocks where !labelIDs.contains(block.id) { targets.append(block.id) }
        cachedDetailTargets = targets
        detailTargetsKey = (missCount, root)
        return cachedDetailTargets
    }

    /// The blocks the hover over `hovered` highlights in the last layout: a
    /// folder's blocks, or the hovered item alone. Built once per layout miss
    /// and hovered item, not per body.
    func highlightedIDs(hovering hovered: NodeID?) -> Set<NodeID> {
        if let highlightKey, highlightKey.miss == missCount, highlightKey.hovered == hovered {
            return cachedHighlight
        }
        if let hovered, let item = item(hovered) {
            switch item.node.kind {
            case .directory, .packageDirectory:
                cachedHighlight = Set((cachedResult?.blocks ?? []).lazy.filter { $0.item.ancestry.contains(hovered) }.map(\.id))
            case .regularFile, .symbolicLink, .other:
                cachedHighlight = [hovered]
            }
        } else {
            cachedHighlight = []
        }
        highlightKey = (missCount, hovered)
        return cachedHighlight
    }

    /// The last layout's item with this ID, through the index.
    func item(_ id: NodeID) -> VisualizationItem? {
        buildIndexes()
        return itemIndex[id].flatMap { index in cachedKey.map { $0.items[index] } }
    }

    /// The hovered item's presentation in the last layout, as
    /// `TreemapHoverResolver` gives it, built once per layout miss and
    /// hovered item, through the indexes rather than by searches.
    func hoverPresentation(hovering hovered: NodeID?) -> TreemapHoverPresentation? {
        if let hoverKey, hoverKey.miss == missCount, hoverKey.hovered == hovered { return cachedHover }
        cachedHover = hovered.flatMap { hovered in
            TreemapHoverResolver.make(item: item(hovered), viewport: cachedResult?.viewport ?? .zero) {
                blockIndex[hovered].flatMap { cachedResult?.blocks[$0].rect }
                    ?? containerIndex[hovered].flatMap { cachedResult?.containers[$0].rect }
            }
        }
        hoverKey = (missCount, hovered)
        return cachedHover
    }

    /// The last layout's individually interactive blocks, the map's
    /// accessibility children.
    func interactiveBlocks() -> [TreemapBlock] {
        if interactiveMiss != missCount {
            cachedInteractive = (cachedResult?.blocks ?? []).filter(\.isIndividuallyInteractive)
            interactiveMiss = missCount
        }
        return cachedInteractive
    }

    private func buildIndexes() {
        guard indexMiss != missCount else { return }
        func refill<Element>(_ index: inout [NodeID: Int], _ elements: [Element], id: (Element) -> NodeID) {
            index.removeAll(keepingCapacity: true)
            for (position, element) in elements.enumerated() where index[id(element)] == nil {
                index[id(element)] = position
            }
        }
        refill(&itemIndex, cachedKey?.items ?? [], id: \.id)
        refill(&blockIndex, cachedResult?.blocks ?? [], id: \.id)
        refill(&containerIndex, cachedResult?.containers ?? [], id: \.id)
        indexMiss = missCount
    }

    private static func bucket(_ viewport: CGRect, by requestedSize: CGFloat) -> CGRect {
        guard viewport.origin.x.isFinite, viewport.origin.y.isFinite,
              viewport.width.isFinite, viewport.height.isFinite,
              viewport.width > 0, viewport.height > 0 else { return .zero }
        let bucketSize = requestedSize.isFinite ? max(1, requestedSize) : 1
        let width = max(bucketSize, floor(viewport.width / bucketSize) * bucketSize)
        let height = max(bucketSize, floor(viewport.height / bucketSize) * bucketSize)
        return CGRect(x: viewport.minX, y: viewport.minY, width: width, height: height)
    }
}

extension ProductRect {
    var cgRect: CGRect { CGRect(x: x, y: y, width: width, height: height) }
}

extension Dictionary {
    /// Fills a held lookup in its kept capacity. Its holder empties
    /// it with `removeAll(keepingCapacity: true)` after each use, so it starts
    /// empty. A repeated key traps, as `init(uniqueKeysWithValues:)` does.
    mutating func refill(uniqueKeysWithValues pairs: some Sequence<(Key, Value)>) {
        assert(isEmpty, "A held lookup is emptied after each use")
        reserveCapacity(pairs.underestimatedCount)
        for (key, value) in pairs {
            guard updateValue(value, forKey: key) == nil else {
                preconditionFailure("Duplicate values for key: '\(key)'")
            }
        }
    }
}

extension VisualizationItem {
    var sharedTreemapItem: DiskitProductCore.VisualizationItem {
        .init(node: .init(id: id, parent: parent, name: node.name, kind: node.kind,
            bytes: weight, depth: node.depth, hiddenDescendantDepth: node.hiddenDescendantDepth),
            branch: branch, ancestry: ancestry, aggregateMemberCount: aggregateMemberCount)
    }
}

/// Native geometry conversion only; squarification and hit policy remain common.
enum TreemapLayout {
    static func make(items: [VisualizationItem], in viewport: CGRect,
                     minimumBlockSize: CGFloat, revision: Revision) -> TreemapLayoutResult {
        var originals: [NodeID: VisualizationItem] = [:]
        return make(items: items, in: viewport, minimumBlockSize: minimumBlockSize, revision: revision,
            originals: &originals)
    }

    /// `originals` is the caller's held item lookup, filled here and emptied
    /// again, keeping its capacity for the next layout.
    static func make(items: [VisualizationItem], in viewport: CGRect, minimumBlockSize: CGFloat,
                     revision: Revision, originals: inout [NodeID: VisualizationItem]) -> TreemapLayoutResult {
        let shared = DiskitProductCore.TreemapLayout.make(items: items.map(\.sharedTreemapItem),
            in: ProductRect(x: viewport.minX, y: viewport.minY, width: viewport.width, height: viewport.height),
            minimumBlockSize: minimumBlockSize, revision: revision)
        originals.refill(uniqueKeysWithValues: items.lazy.map { ($0.id, $0) })
        defer { originals.removeAll(keepingCapacity: true) }
        return TreemapLayoutResult(shared: shared, revision: revision, viewport: shared.viewport.cgRect,
            blocks: shared.blocks.compactMap { block in
                guard let item = originals[block.id] else { return nil }
                return TreemapBlock(item: item, rect: block.rect.cgRect,
                    isIndividuallyInteractive: block.isIndividuallyInteractive, colorBranch: block.colorBranch)
            }, containers: shared.containers.map {
                TreemapContainer(id: $0.id, name: $0.name, rect: $0.rect.cgRect, depth: $0.depth)
            })
    }

    static func hitTest(_ point: CGPoint, in result: TreemapLayoutResult) -> TreemapBlock? {
        let id = DiskitProductCore.TreemapLayout.hitTest(.init(x: point.x, y: point.y), in: result.shared)?.id
        return result.blocks.first { $0.id == id }
    }

    static func hitTestContainerBorder(_ point: CGPoint, in result: TreemapLayoutResult) -> TreemapContainer? {
        let id = DiskitProductCore.TreemapLayout.hitTestContainerBorder(.init(x: point.x, y: point.y), in: result.shared)?.id
        return result.containers.first { $0.id == id }
    }
}

enum SunburstHighlight {
    /// `childrenByParent` is the layout's own, built once per layout by its
    /// holder; without it, this builds one for the call.
    static func subtree(
        root: NodeID?,
        segments: [SunburstSegment],
        childrenByParent: [NodeID: [NodeID]]? = nil
    ) -> Set<NodeID> {
        guard let root,
              let rootSegment = segments.first(where: { $0.id == root }) else {
            return []
        }
        return subtree(of: rootSegment, childrenByParent: childrenByParent ?? Self.childrenByParent(segments))
    }

    /// The highlight from a root segment the caller has found, such as through
    /// its layout cache's index.
    static func subtree(of rootSegment: SunburstSegment,
                        childrenByParent: @autoclosure () -> [NodeID: [NodeID]]) -> Set<NodeID> {
        let root = rootSegment.id
        switch rootSegment.node.kind {
        case .directory, .packageDirectory:
            break
        case .regularFile, .symbolicLink, .other:
            return [root]
        }

        let childrenByParent = childrenByParent()
        var result: Set<NodeID> = [root]
        var pending = [root]
        while let parent = pending.popLast() {
            for child in childrenByParent[parent] ?? [] where result.insert(child).inserted {
                pending.append(child)
            }
        }
        return result
    }

    /// Each folder's child segments, in layout order.
    static func childrenByParent(_ segments: [SunburstSegment]) -> [NodeID: [NodeID]] {
        var childrenByParent: [NodeID: [NodeID]] = [:]
        for segment in segments {
            guard let parent = segment.node.parent else { continue }
            childrenByParent[parent, default: []].append(segment.id)
        }
        return childrenByParent
    }
}

/// What one Sunburst layout derives for its drawing, held by the drawing
/// rather than rebuilt per pointer move or per body: the folder
/// index the hover highlight walks, the highlight of the hovered item, the
/// chart keys' stops, each segment's outline and depth-teeth paths, and the
/// gathered shade's hatch of each shaded segment. A different layout rebuilds
/// all of them; another hovered item, the highlight; a different canvas size,
/// the paths; and other bounds, a hatch. The paths cost one small heap block
/// each (128 bytes for a segment's outline in a scratch measurement, more for
/// wide teeth) while their layout and size last. An observable object only so
/// that a view holds it as a state object; it publishes nothing.
///
/// It also holds each segment's position by ID and the segments of each angle
/// bucket, built when first asked for and dropped by a different layout, so a
/// lookup by ID or a pointer move tests no segment outside its bucket; the
/// gathered segments of one draw, refilled per draw in their kept capacity;
/// and the pointer, which only the callout layer observes.
@MainActor
final class SunburstLayoutCache: ObservableObject {
    private var segments: [SunburstSegment] = []
    private(set) var childrenByParent: [NodeID: [NodeID]] = [:]
    private(set) var keyTargets: [NodeID] = []
    private var highlight: (root: NodeID?, ids: Set<NodeID>)?
    private var pathBounds: CGRect?
    private var outlines: [Path] = []
    private var teeth: [Path?] = []
    private var hatches: [(bounds: CGRect, hatch: GatheredShade.Hatch)?] = []
    private var segmentIndex: [NodeID: Int]?
    /// Bucket `b` holds `hitSegments[hitOffsets[b]..<hitOffsets[b + 1]]`, in layout order.
    private var hitOffsets: [Int] = []
    private var hitSegments: [Int] = []
    private var hitBucketsBuilt = false
    var gatheredScratch: [Int] = []
    let pointer = SunburstPointer()
    static let hitBucketCount = 360

    func update(_ segments: [SunburstSegment]) {
        guard segments != self.segments else { return }
        self.segments = segments
        childrenByParent = SunburstHighlight.childrenByParent(segments)
        // The segments a click selects, Smaller Objects included; an empty
        // one is not drawn (D11 decision).
        keyTargets = segments.compactMap { $0.end.radians > $0.start.radians ? $0.id : nil }
        highlight = nil
        pathBounds = nil
        outlines = []
        teeth = []
        hatches = []
        segmentIndex = nil
        hitBucketsBuilt = false
    }

    /// The segment of `segments` with this ID, the first of its ID, found
    /// through the index.
    func segment(_ id: NodeID, in segments: [SunburstSegment]) -> SunburstSegment? {
        update(segments)
        if segmentIndex == nil {
            segmentIndex = Dictionary(self.segments.indices.lazy.map { (self.segments[$0].id, $0) },
                uniquingKeysWith: { first, _ in first })
        }
        return segmentIndex?[id].map { self.segments[$0] }
    }

    /// The segments the hover over `root` highlights in the current layout,
    /// kept until the hovered item or the layout changes.
    func highlighted(root: NodeID?) -> Set<NodeID> {
        if let highlight, highlight.root == root { return highlight.ids }
        let ids = root.flatMap { segment($0, in: segments) }
            .map { SunburstHighlight.subtree(of: $0, childrenByParent: childrenByParent) } ?? []
        highlight = (root, ids)
        return ids
    }

    /// The segment `SunburstLayout.hitTest` finds under `point`: the first in
    /// layout order that holds it. Every segment that can hold the point's
    /// angle is in the angle's bucket, in layout order, so only those are
    /// tested.
    func hitTest(_ point: CGPoint, chartSide: CGFloat, segments: [SunburstSegment]) -> SunburstSegment? {
        update(segments)
        guard let polar = SunburstLayout.polar(point, chartSide: chartSide), !polar.angle.isNaN else { return nil }
        if !hitBucketsBuilt { buildHitBuckets() }
        let bucket = Self.hitBucket(polar.angle)
        for position in hitOffsets[bucket]..<hitOffsets[bucket + 1] {
            let segment = self.segments[hitSegments[position]]
            if SunburstLayout.holds(segment, radialFraction: polar.radialFraction, angle: polar.angle) { return segment }
        }
        return nil
    }

    /// The bucket of an angle: its share of the turn from -π/2, clamped to
    /// the buckets, so a larger angle never takes an earlier bucket.
    static func hitBucket(_ angle: Double) -> Int {
        let position = ((angle + Double.pi / 2) / (2 * Double.pi) * Double(hitBucketCount)).rounded(.down)
        return Int(min(max(position, 0), Double(hitBucketCount - 1)))
    }

    private func buildHitBuckets() {
        // A segment can hold an angle only from its start up to its end, so it
        // goes in each bucket from its start's to its end's; one with no
        // angles between them, or an unordered (NaN) end, holds none.
        func range(_ segment: SunburstSegment) -> ClosedRange<Int>? {
            let start = segment.start.radians, end = segment.end.radians
            guard !start.isNaN, !end.isNaN, start < end else { return nil }
            return Self.hitBucket(start)...Self.hitBucket(end)
        }
        var counts = Array(repeating: 0, count: Self.hitBucketCount + 1)
        for segment in segments { if let range = range(segment) { for bucket in range { counts[bucket + 1] += 1 } } }
        for bucket in 0..<Self.hitBucketCount { counts[bucket + 1] += counts[bucket] }
        hitOffsets = counts
        var next = counts
        hitSegments = Array(repeating: 0, count: counts[Self.hitBucketCount])
        for (index, segment) in segments.enumerated() {
            guard let range = range(segment) else { continue }
            for bucket in range { hitSegments[next[bucket]] = index; next[bucket] += 1 }
        }
        hitBucketsBuilt = true
    }

    /// The gathered shade's hatch of the segment at `index`, for its outline's
    /// `bounds`, kept while the paths and those bounds last.
    func hatch(at index: Int, in bounds: CGRect) -> GatheredShade.Hatch {
        guard hatches.indices.contains(index) else { return GatheredShade.hatch(in: bounds) }
        if let held = hatches[index], held.bounds == bounds { return held.hatch }
        let hatch = GatheredShade.hatch(in: bounds)
        hatches[index] = (bounds, hatch)
        return hatch
    }

    /// Each segment's outline and, for a segment with hidden descendants,
    /// its depth teeth, in layout order, for a canvas of `bounds`.
    func paths(_ segments: [SunburstSegment], in bounds: CGRect) -> (outlines: [Path], teeth: [Path?]) {
        update(segments)
        if pathBounds != bounds {
            pathBounds = bounds
            outlines = segments.map { segment in
                SunburstSegmentShape(startAngle: segment.start, endAngle: segment.end,
                    innerFraction: segment.innerFraction, outerFraction: segment.outerFraction).path(in: bounds)
            }
            teeth = segments.map { segment in
                guard segment.node.hasHiddenDescendants else { return nil }
                return DepthOverflowTeethShape(
                    startAngle: segment.start,
                    endAngle: segment.end,
                    innerFraction: segment.outerFraction,
                    outerFraction: min(
                        0.985,
                        segment.outerFraction + min(
                            0.07,
                            0.02 + log2(CGFloat(segment.node.hiddenDescendantDepth + 1)) * 0.012
                        )
                    )
                ).path(in: bounds)
            }
            hatches = Array(repeating: nil, count: segments.count)
        }
        return (outlines, teeth)
    }
}

/// The pointer's place over a Sunburst. Only the callout layer observes it,
/// so a pointer move within one segment redraws the callout and not the
/// segments.
@MainActor
final class SunburstPointer: ObservableObject {
    @Published var point: CGPoint?
}

enum SunburstLayout {
    static func make(items: [VisualizationItem]) -> [SunburstSegment] {
        var originals: [NodeID: VisualizationItem] = [:]
        return make(items: items, originals: &originals)
    }

    /// `originals` is the caller's held item lookup, filled here and emptied
    /// again, keeping its capacity for the next layout.
    static func make(items: [VisualizationItem], originals: inout [NodeID: VisualizationItem]) -> [SunburstSegment] {
        originals.refill(uniqueKeysWithValues: items.lazy.map { ($0.id, $0) })
        defer { originals.removeAll(keepingCapacity: true) }
        let layout = HierarchyLayout(items: items.map(\.sharedTreemapItem), treemap: false,
            width: 1000, height: 1000)
        guard let center = layout.sunburstCenter else { return [] }
        let radius = center.radius / 0.30
        return layout.regions.compactMap { region in
            guard var node = originals[region.item.id]?.node else { return nil }
            node.hasHiddenDescendants = region.item.node.hasHiddenDescendants
            node.hiddenDescendantDepth = region.item.node.hiddenDescendantDepth
            return SunburstSegment(node: node, start: .radians(region.start),
                end: .radians(region.start + region.sweep), innerFraction: region.inner / radius,
                outerFraction: region.outer / radius, branch: region.item.branch,
                aggregateMemberCount: region.item.aggregateMemberCount)
        }
    }

    static func hitTest(
        _ point: CGPoint,
        chartSide: CGFloat,
        segments: [SunburstSegment]
    ) -> SunburstSegment? {
        guard let polar = polar(point, chartSide: chartSide) else { return nil }
        return segments.first { holds($0, radialFraction: polar.radialFraction, angle: polar.angle) }
    }

    /// A chart point's distance from the center, as a fraction of the radius,
    /// and its angle from -π/2 to 3π/2; nil for an empty chart.
    static func polar(_ point: CGPoint, chartSide: CGFloat) -> (radialFraction: CGFloat, angle: Double)? {
        guard chartSide > 0 else { return nil }
        let center = CGPoint(x: chartSide / 2, y: chartSide / 2)
        let dx = point.x - center.x
        let dy = point.y - center.y
        let radialFraction = hypot(dx, dy) / (chartSide / 2)
        var angle = atan2(dy, dx)
        if angle < -Double.pi / 2 { angle += 2 * Double.pi }
        return (radialFraction, angle)
    }

    /// Whether `segment` holds the point at this radial fraction and angle.
    static func holds(_ segment: SunburstSegment, radialFraction: CGFloat, angle: Double) -> Bool {
        radialFraction >= segment.innerFraction
            && radialFraction <= segment.outerFraction
            && angle >= segment.start.radians
            && angle < segment.end.radians
    }

}

struct SmallObjectAggregate: Identifiable, Hashable, Sendable {
    let id: NodeID
    let parent: NodeID
    let memberCount: Int
    let members: [PresentedNode]
    let bytes: UInt64

    init(
        id: NodeID,
        parent: NodeID,
        memberCount: Int? = nil,
        members: [PresentedNode],
        bytes: UInt64
    ) {
        self.id = id
        self.parent = parent
        self.memberCount = memberCount ?? members.count
        self.members = members
        self.bytes = bytes
    }
}

struct SunburstSegmentShape: Shape {
    let startAngle: Angle
    let endAngle: Angle
    let innerFraction: CGFloat
    let outerFraction: CGFloat

    func path(in rect: CGRect) -> Path {
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let radius = min(rect.width, rect.height) / 2
        let outer = radius * outerFraction
        let inner = radius * innerFraction
        var path = Path()
        path.addArc(center: center, radius: outer, startAngle: startAngle, endAngle: endAngle, clockwise: false)
        path.addArc(center: center, radius: inner, startAngle: endAngle, endAngle: startAngle, clockwise: true)
        path.closeSubpath()
        return path
    }
}

struct DepthOverflowTeethShape: Shape {
    let startAngle: Angle
    let endAngle: Angle
    let innerFraction: CGFloat
    let outerFraction: CGFloat

    func path(in rect: CGRect) -> Path {
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let radius = min(rect.width, rect.height) / 2
        let start = startAngle.radians
        let end = endAngle.radians
        let span = max(0, end - start)
        let count = max(1, min(9, Int(span / 0.08)))
        var result = Path()
        for index in 0..<count {
            let slot = span / Double(count)
            let left = start + slot * (Double(index) + 0.13)
            let right = start + slot * (Double(index) + (index.isMultiple(of: 2) ? 0.68 : 0.78))
            let outerScale = index.isMultiple(of: 3) ? 1.0 : 0.72
            let inner = radius * innerFraction
            let outer = radius * (innerFraction + (outerFraction - innerFraction) * outerScale)
            result.move(to: point(center: center, radius: inner, angle: left))
            result.addLine(to: point(center: center, radius: outer, angle: left))
            result.addArc(center: center, radius: outer, startAngle: .radians(left), endAngle: .radians(right), clockwise: false)
            result.addLine(to: point(center: center, radius: inner, angle: right))
            result.addArc(center: center, radius: inner, startAngle: .radians(right), endAngle: .radians(left), clockwise: true)
            result.closeSubpath()
        }
        return result
    }

    private func point(center: CGPoint, radius: CGFloat, angle: Double) -> CGPoint {
        CGPoint(x: center.x + radius * cos(angle), y: center.y + radius * sin(angle))
    }
}

private enum SunburstPalette {
    private static let colors: [Color] = [
        Color(red: 0.18, green: 0.52, blue: 0.96),
        Color(red: 0.08, green: 0.72, blue: 0.78),
        Color(red: 0.20, green: 0.76, blue: 0.48),
        Color(red: 0.72, green: 0.82, blue: 0.20),
        Color(red: 0.98, green: 0.68, blue: 0.16),
        Color(red: 0.96, green: 0.38, blue: 0.28),
        Color(red: 0.90, green: 0.28, blue: 0.62),
        Color(red: 0.62, green: 0.34, blue: 0.92),
        Color(red: 0.38, green: 0.42, blue: 0.94),
    ]

    private static func fillOpacity(depth: Int) -> Double { max(0.78, 1 - Double(depth - 1) * 0.035) }
    private static func textOpacity(depth: Int) -> Double { max(0.82, 1 - Double(depth - 1) * 0.04) }
    private static let fills = depthTable(colors, opacity: fillOpacity)
    private static let lightTextFills = depthTable(lightText, opacity: textOpacity)
    private static let darkTextFills = depthTable(darkText, opacity: textOpacity)

    /// Each colour at each depth's opacity, from depth 1 to the first depth
    /// whose opacity the next depth repeats, the floor every deeper depth
    /// shares. Made once, so a segment or row takes its colour from the table
    /// rather than making one per draw or body.
    private static func depthTable(_ colors: [Color], opacity: (Int) -> Double) -> [[Color]] {
        var depth = 1
        while opacity(depth) != opacity(depth + 1) { depth += 1 }
        return colors.map { color in (1...depth).map { color.opacity(opacity($0)) } }
    }

    /// `table`'s colour for a depth of at least 1; any other depth is made.
    private static func color(_ table: [[Color]], _ colors: [Color], index: Int, depth: Int,
                              opacity: (Int) -> Double) -> Color {
        guard depth >= 1 else { return colors[index].opacity(opacity(depth)) }
        let row = table[index]
        return row[min(depth, row.count) - 1]
    }

    static func color(branch: Int, depth: Int) -> Color {
        let colorIndex = (branch * 3 + max(0, depth - 1)) % colors.count
        return color(fills, colors, index: colorIndex, depth: depth, opacity: fillOpacity)
    }

    static func textColor(branch: Int, depth: Int, colorScheme: ColorScheme) -> Color {
        let dark = colorScheme == .dark
        let palette = dark ? darkText : lightText
        let colorIndex = (branch * 3 + max(0, depth - 1)) % palette.count
        return color(dark ? darkTextFills : lightTextFills, palette, index: colorIndex, depth: depth,
            opacity: textOpacity)
    }

    /// The text colours, held rather than made per call.
    private static let lightText: [Color] = [
        Color(red: 0.00, green: 0.29, blue: 0.68),
        Color(red: 0.00, green: 0.38, blue: 0.43),
        Color(red: 0.00, green: 0.40, blue: 0.30),
        Color(red: 0.42, green: 0.42, blue: 0.00),
        Color(red: 0.62, green: 0.32, blue: 0.00),
        Color(red: 0.68, green: 0.15, blue: 0.10),
        Color(red: 0.66, green: 0.08, blue: 0.36),
        Color(red: 0.42, green: 0.16, blue: 0.63),
        Color(red: 0.25, green: 0.23, blue: 0.62),
    ]
    private static let darkText: [Color] = [
        Color(red: 0.38, green: 0.68, blue: 1.00),
        Color(red: 0.28, green: 0.82, blue: 0.84),
        Color(red: 0.35, green: 0.86, blue: 0.67),
        Color(red: 0.82, green: 0.88, blue: 0.35),
        Color(red: 1.00, green: 0.70, blue: 0.32),
        Color(red: 1.00, green: 0.48, blue: 0.40),
        Color(red: 1.00, green: 0.49, blue: 0.72),
        Color(red: 0.77, green: 0.52, blue: 0.96),
        Color(red: 0.61, green: 0.61, blue: 1.00),
    ]

    static let overflowColor = Color(red: 0.22, green: 0.55, blue: 0.96)
}

/// Each meaningful sibling branch owns one hue. Depth changes only luminance,
/// making nested rectangles read as one group without collapsing neighboring
/// large branches into similar colors.
enum TreemapHierarchyPalette {
    static func components(family: Int, depth: Int) -> DiskitProductCore.TreemapHierarchyColorComponents {
        DiskitProductCore.TreemapHierarchyPalette.components(family: family, depth: depth)
    }

    static func color(family: Int, depth: Int) -> Color {
        let components = components(family: family, depth: depth)
        return Color(
            red: components.red,
            green: components.green,
            blue: components.blue
        )
    }
}

enum ByteText {
    static func format(_ bytes: UInt64, locale: Locale = .current) -> String {
        let value = Int64(clamping: bytes)
        return ByteCountFormatStyle(
            style: .file,
            allowedUnits: .all,
            spellsOutZero: false,
            includesActualByteCount: false
        )
        .locale(locale)
        .format(value)
    }

    /// A size in each unit and digit count the format gives, up to hundreds
    /// of petabytes, from which a layout takes the widest size text.
    static func widthSamples(locale: Locale = .current) -> [String] {
        var value: UInt64 = 8
        return (0..<18).map { _ in
            defer { value = value * 10 + 8 }
            return format(value, locale: locale)
        }
    }

    /// The samples for each locale, formatted once.
    @MainActor private static var widthSampleCache: [String: [String]] = [:]

    @MainActor static func cachedWidthSamples(locale: Locale = .current) -> [String] {
        if let samples = widthSampleCache[locale.identifier] { return samples }
        let samples = widthSamples(locale: locale)
        widthSampleCache[locale.identifier] = samples
        return samples
    }

    /// The exact byte count, for accessibility content.
    static func exact(_ bytes: UInt64, locale: Locale = .current) -> String {
        ProductText.strings(.size_bytes, [bytes.formatted(.number.locale(locale))])
    }
}

enum FileTypeText {
    static func percentage(
        _ bytes: UInt64,
        total: UInt64,
        locale: Locale = .current
    ) -> String {
        guard total > 0 else { return 0.formatted(.percent.locale(locale)) }
        return (Double(bytes) / Double(total)).formatted(
            .percent
                .precision(.fractionLength(1))
                .locale(locale)
        )
    }

    static func accessibilityLabel(row: FileTypeRow, total: UInt64) -> String {
        ProductText.render(ProductMessage(.file_type_row_accessible, arguments: [
            "type": row.type, "percent": percentage(row.allocatedBytes, total: total),
            "size": ByteText.format(row.allocatedBytes)]))
    }
}
