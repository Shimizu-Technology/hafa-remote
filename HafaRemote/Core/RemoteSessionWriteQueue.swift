import Foundation
import os

/// A press or swipe pad owns its input until the write starts.
final class RemoteInputLifetime: Sendable {
    let repeatID: UUID?
    private let state = OSAllocatedUnfairLock(initialState: true)

    init(coalescesRepeats: Bool = true) {
        repeatID = coalescesRepeats ? UUID() : nil
    }

    var isActive: Bool { state.withLock { $0 } }

    func release() { state.withLock { $0 = false } }
}

struct RemoteSessionPreWriteDrop: Error {}

/// Checked again where a driver hands a command to its transport.
enum RemoteCommandWriteContext {
    @TaskLocal static var authorize: (@Sendable () throws -> Void)?

    static func check() throws {
        try Task.checkCancellation()
        try authorize?()
    }
}

/// One ingress for synchronous input and asynchronous session requests. The lock orders admission
/// when SwiftUI calls in, before a task can suspend or reach a driver. Only the session drains it.
final class RemoteSessionWriteQueue: Sendable {
    struct Scope: Equatable, Sendable {
        let generation: UUID
        let deviceKey: String
        let connectionID = UUID()
    }

    final class Entry: Sendable {
        let sequence: UInt64
        let scope: Scope
        let lifetime: RemoteInputLifetime?
        let startedAt: ContinuousClock.Instant
        let run: @Sendable (Entry) async throws -> Void
        private let completion: @Sendable (Result<Void, Error>) -> Void
        private let result = RemoteSessionTimeoutRace<Void>()
        private struct State: Sendable {
            var task: Task<Void, Error>?
            var cancelled = false
            var writing = false
        }
        private let state = OSAllocatedUnfairLock(initialState: State())

        init(
            sequence: UInt64, scope: Scope, lifetime: RemoteInputLifetime?,
            startedAt: ContinuousClock.Instant,
            run: @escaping @Sendable (Entry) async throws -> Void,
            completion: @escaping @Sendable (Result<Void, Error>) -> Void
        ) {
            self.sequence = sequence
            self.scope = scope
            self.lifetime = lifetime
            self.startedAt = startedAt
            self.run = run
            self.completion = completion
        }

        func install(_ task: Task<Void, Error>) {
            let cancelled = state.withLock {
                $0.task = task
                return $0.cancelled
            }
            if cancelled { task.cancel() }
        }

        func cancel(includingStartedWrite: Bool) {
            let task = state.withLock { state -> Task<Void, Error>? in
                guard includingStartedWrite || !state.writing else { return nil }
                state.cancelled = true
                return state.task
            }
            task?.cancel()
        }

        private var maximumAge: Duration { lifetime?.repeatID == nil ? .seconds(3) : .milliseconds(250) }

        @discardableResult
        func check(now: ContinuousClock.Instant) throws -> Duration {
            try Task.checkCancellation()
            let remaining = now.duration(to: startedAt.advanced(by: maximumAge))
            guard !state.withLock({ $0.cancelled }), lifetime?.isActive != false, remaining > .zero else {
                throw RemoteSessionPreWriteDrop()
            }
            return remaining
        }

        func beganWriting(checkAgeAt now: ContinuousClock.Instant?) throws {
            if let now { try check(now: now) }
            try state.withLock {
                guard !$0.cancelled else { throw RemoteSessionPreWriteDrop() }
                $0.writing = true
            }
        }

        func finish(_ outcome: Result<Void, Error>) {
            state.withLock { $0.task = nil }
            let outcome = outcome.mapError { $0 is RemoteSessionPreWriteDrop ? CancellationError() : $0 }
            result.resolve(outcome)
            completion(outcome)
        }

        func wait() async throws {
            try await withCheckedThrowingContinuation { result.install($0) }
        }
    }

    private struct State: Sendable {
        var scope: Scope?
        var sequence: UInt64 = 0
        var draining = false
        var waiting: [Entry] = []
        var active: Entry?
        var pendingRepeats: [UUID: UInt64] = [:]
    }

    private let state: OSAllocatedUnfairLock<State>

    init(scope: Scope?) {
        state = OSAllocatedUnfairLock(initialState: State(scope: scope))
    }

    var scope: Scope? { state.withLock { $0.scope } }
    var waitingCount: Int { state.withLock { $0.waiting.count } }
    var hasWork: Bool { state.withLock { $0.draining } }

    func append(
        scope: Scope, lifetime: RemoteInputLifetime?, startedAt: ContinuousClock.Instant,
        run: @escaping @Sendable (Entry) async throws -> Void,
        completion: @escaping @Sendable (Result<Void, Error>) -> Void
    ) -> (entry: Entry, startDrain: Bool)? {
        state.withLock {
            guard $0.scope == scope else { return nil }
            guard lifetime?.isActive != false else { return nil }
            if let id = lifetime?.repeatID, $0.pendingRepeats[id] != nil { return nil }
            $0.sequence += 1
            if let id = lifetime?.repeatID { $0.pendingRepeats[id] = $0.sequence }
            let entry = Entry(
                sequence: $0.sequence, scope: scope, lifetime: lifetime, startedAt: startedAt, run: run,
                completion: completion)
            $0.waiting.append(entry)
            let startDrain = !$0.draining
            $0.draining = true
            return (entry, startDrain)
        }
    }

    func next() -> Entry? {
        state.withLock {
            guard !$0.waiting.isEmpty else {
                $0.draining = false
                return nil
            }
            let entry = $0.waiting.removeFirst()
            $0.active = entry
            return entry
        }
    }

    /// Caller cancellation can remove pending work. A started write stays owned until its result.
    func cancel(_ entry: Entry) {
        let wasWaiting = state.withLock { state in
            guard let index = state.waiting.firstIndex(where: { $0.sequence == entry.sequence }) else {
                return false
            }
            state.waiting.remove(at: index)
            Self.clearRepeatSlot(for: entry, in: &state)
            return true
        }
        if wasWaiting {
            entry.finish(.failure(CancellationError()))
        } else {
            entry.cancel(includingStartedWrite: false)
        }
    }

    func beganWriting(_ entry: Entry, checkAgeAt now: ContinuousClock.Instant?) throws {
        try state.withLock {
            guard $0.scope == entry.scope else { throw RemoteSessionPreWriteDrop() }
            try entry.beganWriting(checkAgeAt: now)
            Self.clearRepeatSlot(for: entry, in: &$0)
        }
    }

    func finish(_ entry: Entry, outcome: Result<Void, Error>) {
        state.withLock {
            Self.clearRepeatSlot(for: entry, in: &$0)
            $0.active = nil
        }
        entry.finish(outcome)
    }

    private static func clearRepeatSlot(for entry: Entry, in state: inout State) {
        // Once a repeat starts writing, a newer tick can own this hold's pending slot.
        if let id = entry.lifetime?.repeatID, state.pendingRepeats[id] == entry.sequence {
            state.pendingRepeats[id] = nil
        }
    }

    func setScope(_ scope: Scope?, cancellingActive: Bool = false, except: Entry? = nil) {
        let (waiting, active) = state.withLock { state -> ([Entry], Entry?) in
            guard state.scope != scope || cancellingActive else { return ([], nil) }
            state.scope = scope
            let waiting = state.waiting
            state.waiting.removeAll()
            state.pendingRepeats.removeAll()
            return (
                waiting, cancellingActive && state.active?.sequence != except?.sequence ? state.active : nil
            )
        }
        for entry in waiting { entry.finish(.failure(CancellationError())) }
        active?.cancel(includingStartedWrite: true)
    }
}
