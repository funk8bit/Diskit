/// Timing choices are explicit so migration does not silently change a host's
/// established presentation cadence. Hosts execute sleeps and projection work.
public struct RefreshPolicy: Sendable {
    public let progressDelay: Duration
    public let progressiveNodeLimit: UInt64?
    public let fileTypeDelay: Duration
    public init(progressDelay: Duration, progressiveNodeLimit: UInt64?, fileTypeDelay: Duration) {
        self.progressDelay = max(.zero, progressDelay)
        self.progressiveNodeLimit = progressiveNodeLimit
        self.fileTypeDelay = max(.zero, fileTypeDelay)
    }
    public static let linux = RefreshPolicy(progressDelay: .zero, progressiveNodeLimit: nil,
                                             fileTypeDelay: .milliseconds(75))
    public static let macOS = RefreshPolicy(progressDelay: .milliseconds(600), progressiveNodeLimit: 100_000,
                                             fileTypeDelay: .zero)
}

public struct RefreshTicket: Sendable, Equatable {
    fileprivate let generation: UInt64
    public let delay: Duration
}

/// One projection at a time, with at most one follow-up. Terminal/interactive
/// requests bypass progressive pauses and promote pending delayed requests.
/// Reset invalidates every outstanding ticket, including late completions.
public struct RefreshScheduler: Sendable {
    public enum Request: Sendable, Equatable {
        case progress(nodes: UInt64)
        case immediate
    }
    public let policy: RefreshPolicy
    public private(set) var paused = false
    private var generation: UInt64 = 0
    private var ticket: RefreshTicket?
    private var running = false
    private var immediate = false
    private var pending: Request?

    public init(policy: RefreshPolicy) { self.policy = policy }
    public mutating func reset() {
        generation &+= 1; ticket = nil; running = false; pending = nil; paused = false; immediate = false
    }
    public func accepts(_ value: RefreshTicket) -> Bool { ticket == value }

    /// Returns a ticket only when the host should start/replace its worker.
    public mutating func request(_ request: Request) -> RefreshTicket? {
        if case let .progress(nodes) = request,
           let limit = policy.progressiveNodeLimit, nodes > limit {
            // Never discard an immediate/terminal request in favor of a
            // progressive pause, including one queued behind running work.
            if immediate || pending == .immediate { return nil }
            if !paused { reset(); paused = true }
            return nil
        }
        if case .immediate = request { paused = false }
        if paused { return nil }
        if let current = ticket {
            if running {
                if pending != .immediate { pending = request }
                return nil
            }
            // A queued worker reads the latest snapshot, so no follow-up is
            // needed until it starts. Immediate intent bypasses its timer.
            if request == .immediate {
                immediate = true
                if current.delay > .zero { return makeTicket(delay: .zero) }
            }
            return nil
        }
        immediate = request == .immediate
        return makeTicket(delay: immediate ? .zero : policy.progressDelay)
    }
    public mutating func begin(_ value: RefreshTicket) -> Bool {
        guard accepts(value), !running else { return false }
        running = true
        return true
    }
    public mutating func complete(_ value: RefreshTicket) -> RefreshTicket? {
        guard accepts(value), running else { return nil }
        ticket = nil; running = false; immediate = false
        let next = pending; pending = nil
        return next.flatMap { request($0) }
    }
    private mutating func makeTicket(delay: Duration) -> RefreshTicket {
        generation &+= 1
        let next = RefreshTicket(generation: generation, delay: delay)
        ticket = next
        return next
    }
}
