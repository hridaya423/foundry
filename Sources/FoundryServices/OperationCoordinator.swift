import Foundation
import os
public final class OperationCoordinator: Sendable {
    private static let maxRetainedTerminalOperations = 256
    private static let terminalPhases: Set<OperationPhase> = [.completed, .failed, .cancelled]

    private struct State {
        var states: [UUID: OperationSnapshot] = [:]
        var terminalOrder: [UUID] = []
        var terminalHead = 0
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    public init() {}
    public func start(retryDescriptor: RetryDescriptor? = nil) -> UUID {
        let id = UUID()
        state.withLock { state in
            state.states[id] = OperationSnapshot(
                id: id,
                phase: .assessing,
                progress: nil,
                retryDescriptor: retryDescriptor,
                request: retryDescriptor?.request
            )
        }
        return id
    }
    public func retry(id: UUID) -> OperationSnapshot? {
        state.withLock { state in
            guard let prior = state.states[id],
                  prior.phase == .failed || prior.phase == .cancelled,
                  let descriptor = prior.retryDescriptor,
                  descriptor.currentAttempt < descriptor.maxAttempts
            else { return nil }
            let next = RetryDescriptor(
                request: OperationRequestToken(UUID().uuidString),
                originalRequest: descriptor.originalRequest,
                currentAttempt: descriptor.currentAttempt + 1,
                maxAttempts: descriptor.maxAttempts,
                delayNanoseconds: descriptor.delayNanoseconds
            )
            let snapshot = OperationSnapshot(
                id: UUID(),
                phase: .assessing,
                progress: nil,
                retryDescriptor: next,
                request: next.request
            )
            state.states[snapshot.id] = snapshot
            return snapshot
        }
    }
    @discardableResult
    public func update(
        id: UUID,
        phase: OperationPhase,
        progress: OperationProgress?,
        failure: OperationFailure? = nil
    ) -> Bool {
        state.withLock { state in
            guard let current = state.states[id], !current.phase.terminal else { return false }
            guard Self.isLegalTransition(from: current.phase, to: phase) else { return false }
            state.states[id] = OperationSnapshot(
                id: id,
                phase: phase,
                progress: progress,
                failure: failure,
                retryDescriptor: current.retryDescriptor,
                request: current.request
            )
            if Self.terminalPhases.contains(phase) {
                state.terminalOrder.append(id)
                let retained = state.terminalOrder.count - state.terminalHead
                if retained > Self.maxRetainedTerminalOperations {
                    let evicted = state.terminalOrder[state.terminalHead]
                    state.terminalHead += 1
                    state.states.removeValue(forKey: evicted)
                    if state.terminalHead >= Self.maxRetainedTerminalOperations {
                        state.terminalOrder.removeFirst(state.terminalHead)
                        state.terminalHead = 0
                    }
                }
            }
            return true
        }
    }
    @discardableResult
    public func updateProgress(id: UUID, progress: OperationProgress) -> Bool {
        state.withLock { state in
            guard let current = state.states[id], !current.phase.terminal else { return false }
            state.states[id] = OperationSnapshot(
                id: id,
                phase: current.phase,
                progress: progress,
                failure: current.failure,
                retryDescriptor: current.retryDescriptor,
                request: current.request
            )
            return true
        }
    }
    public func snapshot(id: UUID) -> OperationSnapshot? { state.withLock { $0.states[id] } }

    private static func isLegalTransition(from current: OperationPhase, to next: OperationPhase) -> Bool {
        switch current {
        case .assessing:
            return next == .awaitingConsent || next == .provisioning || next == .downloading
                || next == .processing || next == .failed || next == .cancelled
        case .awaitingConsent:
            return next == .provisioning || next == .failed || next == .cancelled
        case .provisioning:
            return next == .downloading || next == .processing || next == .completed
                || next == .failed || next == .cancelled
        case .downloading:
            return next == .verifying || next == .failed || next == .cancelled
        case .verifying:
            return next == .processing || next == .failed || next == .cancelled
        case .processing:
            return next == .committing || next == .completed || next == .failed || next == .cancelled
        case .committing:
            return next == .completed || next == .failed || next == .cancelled
        case .completed, .failed, .cancelled:
            return false
        }
    }
}
