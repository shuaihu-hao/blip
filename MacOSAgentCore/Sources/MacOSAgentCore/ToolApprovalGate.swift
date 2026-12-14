import Foundation

public enum ToolApprovalDecision: Sendable, Equatable {
    case approved
    case rejected(reason: String? = nil)
}

/// Coordinates human-in-the-loop approval between the background AgentLoop and SwiftUI views.
public actor ToolApprovalGate {
    private var waiters: [String: CheckedContinuation<ToolApprovalDecision, Never>] = [:]
    private var preResolved: [String: ToolApprovalDecision] = [:]

    public init() {}

    /// Suspends the AgentLoop until the UI calls `resolve(callID:decision:)` or the task is cancelled.
    public func waitForDecision(callID: String) async -> ToolApprovalDecision {
        if let existing = preResolved.removeValue(forKey: callID) {
            return existing
        }

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: .rejected(reason: "Task cancelled"))
                    return
                }
                waiters[callID] = continuation
            }
        } onCancel: {
            Task { await self.cancelWaiter(callID: callID) }
        }
    }

    /// Called by the floating UI when the user clicks "Allow" or "Deny".
    public func resolve(callID: String, decision: ToolApprovalDecision) {
        if let waiter = waiters.removeValue(forKey: callID) {
            waiter.resume(returning: decision)
        } else {
            preResolved[callID] = decision
        }
    }

    /// Rejects all pending approvals (e.g., when closing the floating panel).
    public func cancelAll(reason: String = "Session cancelled") {
        let pending = waiters
        waiters.removeAll()
        preResolved.removeAll()
        for (_, waiter) in pending {
            waiter.resume(returning: .rejected(reason: reason))
        }
    }

    private func cancelWaiter(callID: String) {
        if let waiter = waiters.removeValue(forKey: callID) {
            waiter.resume(returning: .rejected(reason: "Task cancelled"))
        }
    }
}
