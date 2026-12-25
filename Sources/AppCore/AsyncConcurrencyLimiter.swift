import Foundation
import os

/// Cancellation-safe async semaphore bounding concurrent background work (for example git probes or `gh` calls).
/// Cancelling a task while it waits in the queue removes its waiter immediately without leaking a permit.
public final class AsyncConcurrencyLimiter: @unchecked Sendable {
    public let limit: Int

    private struct State {
        var available: Int
        var waiters: [(id: UUID, continuation: CheckedContinuation<Void, any Error>)] = []
        var cancelledBeforeEnqueue: Set<UUID> = []
    }

    private let state: OSAllocatedUnfairLock<State>

    public init(limit: Int) {
        let clamped = max(1, limit)
        self.limit = clamped
        self.state = OSAllocatedUnfairLock(initialState: State(available: clamped))
    }

    /// Snapshot of currently available permits (for diagnostics and tests).
    public var availablePermits: Int {
        state.withLock { $0.available }
    }

    /// Snapshot of tasks currently waiting in the queue (for diagnostics and tests).
    public var waiterCount: Int {
        state.withLock { $0.waiters.count }
    }

    /// Acquires one permit, suspending until one is available or the task is cancelled.
    public func acquire() async throws {
        if Task.isCancelled { throw CancellationError() }
        let acquiredImmediately = state.withLock { s -> Bool in
            if s.available > 0 {
                s.available -= 1
                return true
            }
            return false
        }
        if acquiredImmediately { return }

        let id = UUID()
        defer {
            state.withLock { _ = $0.cancelledBeforeEnqueue.remove(id) }
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                enum Action { case resumeOK, resumeCancelled, queued }
                let action: Action = state.withLock { s in
                    if s.cancelledBeforeEnqueue.remove(id) != nil || Task.isCancelled {
                        return .resumeCancelled
                    }
                    if s.available > 0 {
                        s.available -= 1
                        return .resumeOK
                    }
                    s.waiters.append((id, continuation))
                    return .queued
                }
                switch action {
                case .resumeOK: continuation.resume()
                case .resumeCancelled: continuation.resume(throwing: CancellationError())
                case .queued: break
                }
            }
        } onCancel: {
            let cancelled: CheckedContinuation<Void, any Error>? = state.withLock { s in
                if let index = s.waiters.firstIndex(where: { $0.id == id }) {
                    return s.waiters.remove(at: index).continuation
                }
                s.cancelledBeforeEnqueue.insert(id)
                return nil
            }
            cancelled?.resume(throwing: CancellationError())
        }
    }

    /// Releases one permit, handing it directly to the oldest queued waiter if any.
    public func release() {
        let next: CheckedContinuation<Void, any Error>? = state.withLock { s in
            if !s.waiters.isEmpty {
                return s.waiters.removeFirst().continuation
            }
            s.available = min(limit, s.available + 1)
            return nil
        }
        next?.resume()
    }

    /// Runs `body` while holding one permit, guaranteeing release on normal return, error, or cancellation.
    public func withPermit<T>(_ body: () async throws -> T) async throws -> T {
        try await acquire()
        defer { release() }
        return try await body()
    }
}
