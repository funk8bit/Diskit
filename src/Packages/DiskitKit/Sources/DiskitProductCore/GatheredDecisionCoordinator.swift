import Foundation

public enum GatheredPromptKind: String, Codable, Sendable { case collision, delete }

public struct GatheredPrompt: Codable, Sendable {
    public let id: UInt64
    public let kind: GatheredPromptKind
    public let name: String
    public let directory: Bool
    public let replacementAllowed: Bool

    public func allows(_ decision: GatheredDecision) -> Bool {
        switch (kind, decision) {
        case (_, .cancel), (_, .skip), (.delete, .delete), (.collision, .keepBoth): true
        case (.collision, .replace): replacementAllowed
        default: false
        }
    }
}

/// One decision channel per product session. Continuations are always resumed
/// outside the lock. Run identity and monotonic prompt IDs reject late answers;
/// cancellation also closes the pre-registration race and clears Apply to all.
public final class GatheredDecisionCoordinator: @unchecked Sendable {
    private let lock = NSLock()
    private var run: UInt64?
    private var nextPrompt: UInt64 = 0
    private var current: GatheredPrompt?
    private var waiter: CheckedContinuation<GatheredDecision, Never>?
    private var defaults: [GatheredPromptKind: GatheredDecision] = [:]
    public init() {}
    public var prompt: GatheredPrompt? { lock.withLock { current } }

    public func begin(run: UInt64) {
        let prior = lock.withLock {
            let prior = waiter
            self.run = run; current = nil; waiter = nil; defaults = [:]
            return prior
        }
        prior?.resume(returning: .cancel)
    }
    public func cancel(run expected: UInt64? = nil) {
        let prior = lock.withLock { () -> CheckedContinuation<GatheredDecision, Never>? in
            if let expected, run != expected { return nil }
            let prior = waiter
            run = nil; current = nil; waiter = nil; defaults = [:]
            return prior
        }
        prior?.resume(returning: .cancel)
    }
    @discardableResult public func resolve(id: UInt64, decision: GatheredDecision, applyAll: Bool) -> Bool {
        let prior = lock.withLock { () -> CheckedContinuation<GatheredDecision, Never>? in
            guard let prompt = current, prompt.id == id, prompt.allows(decision), let waiter else { return nil }
            if applyAll && decision != .cancel { defaults[prompt.kind] = decision }
            if decision == .cancel { run = nil; defaults = [:] }
            current = nil; self.waiter = nil
            return waiter
        }
        prior?.resume(returning: decision)
        return prior != nil
    }
    public func request(run expected: UInt64, kind: GatheredPromptKind, name: String,
                        directory: Bool, replacementAllowed: Bool,
                        didChange: @escaping @Sendable () -> Void) async throws -> GatheredDecision {
        let result = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let immediate: GatheredDecision? = lock.withLock {
                    guard run == expected, !Task.isCancelled else { return .cancel }
                    // Operations are ordered; reject overlapping requests rather
                    // than overwriting and leaking an existing continuation.
                    guard waiter == nil else { return .cancel }
                    nextPrompt &+= 1
                    let prompt = GatheredPrompt(id: nextPrompt, kind: kind, name: name,
                        directory: directory, replacementAllowed: replacementAllowed)
                    if let value = defaults[kind], prompt.allows(value) { return value }
                    current = prompt; waiter = continuation
                    return nil
                }
                if let immediate { continuation.resume(returning: immediate) }
                else { didChange() }
            }
        } onCancel: {
            self.cancel(run: expected)
            didChange()
        }
        guard result != .cancel else { throw CancellationError() }
        try Task.checkCancellation()
        return result
    }
}
