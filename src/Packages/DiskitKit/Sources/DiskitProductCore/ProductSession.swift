import DiskitScanner

public enum RankedSortDirection: Sendable {
    case largestFirst
    case smallestFirst

    public var ascending: Bool { self == .smallestFirst }
}

public enum ResultsMode: String, CaseIterable, Sendable {
    case rankedItems
    case fileType
}

/// The adopted application-session slice. Preferences live for the session;
/// navigation and selection belong to a scan. Native owners execute effects
/// using their existing scheduling, query and presentation boundaries.
public struct ProductSession: Sendable {
    public enum Command: Sendable {
        case setRankedSort(RankedSortDirection)
        case setResultsMode(ResultsMode)
        case select(NodeID?)
        case click(NodeID)
        case navigate(NodeID, retainingSelection: NodeID? = nil)
        case activate(NodeID, parent: NodeID?, kind: NodeKind, context: NavigationContext)
        case back
        case forward
        case parent
        case resetScan(ScanID?)
    }

    public enum Effect: Equatable, Sendable {
        case none
        case refreshRankedItems
        case resultsModeChanged
        case selectionChanged
        case navigationChanged
        case scanReset
    }

    public private(set) var rankedSort: RankedSortDirection = .largestFirst
    public private(set) var resultsMode: ResultsMode = .rankedItems
    // Compose the existing authority. Hosts supply breadcrumbs/metadata and
    // execute refresh effects with their existing asynchronous context guards.
    public var navigation = NavigationState()

    public init() {}

    @discardableResult
    public mutating func apply(_ command: Command) -> Effect {
        switch command {
        case let .setRankedSort(direction):
            guard rankedSort != direction else { return .none }
            rankedSort = direction
            // Sorting changes only the ranked presentation, never selection,
            // focus, history or the context of retained queries.
            return .refreshRankedItems
        case let .setResultsMode(mode):
            guard resultsMode != mode else { return .none }
            resultsMode = mode
            return .resultsModeChanged
        case let .select(node):
            navigation.select(node)
            return .selectionChanged
        case let .click(node):
            navigation.click(node)
            return .selectionChanged
        case let .navigate(node, selection):
            return navigation.navigate(to: node, retainingSelection: selection) ? .navigationChanged : .none
        case let .activate(node, parent, kind, context):
            return navigation.activate(node: node, parent: parent, kind: kind, context: context) ? .navigationChanged : .none
        case .back:
            return navigation.back() ? .navigationChanged : .none
        case .forward:
            return navigation.forward() ? .navigationChanged : .none
        case .parent:
            return navigation.parent() ? .navigationChanged : .none
        case let .resetScan(scan):
            navigation.reset(scan: scan)
            return .scanReset
        }
    }
}
