import Foundation
import Observation
import Testing

/// Gives each test case its own watchdog and teardown, including parameterized cases.
/// The watchdog does not have to join an operation that ignored cancellation.
struct DeterministicTestScope: SuiteTrait, TestTrait, TestScoping {
    var isRecursive: Bool { true }

    func provideScope(
        for test: Test, testCase: Test.Case?,
        performing function: @Sendable () async throws -> Void
    ) async throws {
        guard testCase != nil else {
            try await function()
            return
        }

        let resources = DeterministicTestResources()
        try await DeterministicTestResources.$current.withValue(resources) {
            let result = await runTestBody(function, resources: resources)
            // Parked work is released synchronously, so even a cancelled run never leaves a
            // fixture suspended; only the async disconnects get a bounded phase.
            resources.releaseParked()
            let cleanup = await runTestPhase(for: .seconds(10), "disconnecting test fixtures") {
                await resources.disconnectAll()
            }
            // A teardown problem never hides the test's own failure.
            if case .failure(let cleanupError) = cleanup {
                if case .failure = result {
                    Issue.record(cleanupError)
                } else {
                    throw cleanupError
                }
            }
            try result.get()
        }
    }
}

/// Runs the test body beside a watchdog in one task group, so the body never outlives this
/// scope. On timeout the watchdog releases every parked fixture, which lets a body blocked on
/// test state finish instead of hanging the run.
private func runTestBody(
    _ function: @Sendable () async throws -> Void, resources: DeterministicTestResources
) async -> Result<Void, Error> {
    let phase = "waiting for a test event"
    let timeout = Duration.seconds(45)
    do {
        try await withoutActuallyEscaping(function) { body in
            try await withThrowingTaskGroup(of: Bool.self) { group in
                group.addTask {
                    try await body()
                    return true
                }
                group.addTask {
                    try await Task.sleep(for: timeout)
                    return false
                }
                // Every exit, including cancellation of the whole run, releases parked fixtures
                // before the group joins the body, so the join can never wait on one.
                defer {
                    resources.releaseParked()
                    group.cancelAll()
                }
                guard let finished = try await group.next(), !finished else { return }
                throw DeterministicTestTimeout(phase: phase, timeout: timeout)
            }
        }
        return .success(())
    } catch {
        return .failure(error)
    }
}

/// The losing task is cancelled without joining it. In particular, awaiting an
/// owned Task's value doesn't itself respond to cancellation of the test body.
private func runTestPhase(
    for timeout: Duration, _ phase: String,
    _ work: @escaping @Sendable () async throws -> Void
) async -> Result<Void, Error> {
    let (results, completion) = AsyncStream<Result<Void, Error>>.makeStream()
    let body = Task {
        do {
            try await work()
            completion.yield(.success(()))
        } catch {
            completion.yield(.failure(error))
        }
    }
    let watchdog = Task {
        do {
            try await Task.sleep(for: timeout)
            completion.yield(.failure(DeterministicTestTimeout(phase: phase, timeout: timeout)))
        } catch {}
    }
    defer {
        completion.finish()
        watchdog.cancel()
        body.cancel()
    }
    // The wait runs in its own task so a cancelled run still gives cleanup its full bound.
    let outcome = await Task { await results.first { _ in true } }.value
    return outcome ?? .failure(CancellationError())
}

private struct DeterministicTestTimeout: Error, CustomStringConvertible {
    let phase: String
    let timeout: Duration

    var description: String { "Timed out after \(timeout) while \(phase)." }
}

final class DeterministicTestResources: @unchecked Sendable {
    @TaskLocal static var current: DeterministicTestResources?
    private let lock = NSLock()
    private var cancellation: [@Sendable () -> Void] = []
    private var disconnect: [@Sendable () async -> Void] = []
    private var closed = false

    static func onCancel(_ action: @escaping @Sendable () -> Void) {
        guard let current else { return }
        let runNow = current.lock.withLock {
            if current.closed { return true }
            current.cancellation.append(action)
            return false
        }
        if runNow { action() }
    }

    static func onDisconnect(_ action: @escaping @Sendable () async -> Void) {
        guard let current else { return }
        let runNow = current.lock.withLock {
            if current.closed { return true }
            current.disconnect.append(action)
            return false
        }
        if runNow { Task { await action() } }
    }

    func cleanUp() async {
        releaseParked()
        await disconnectAll()
    }

    /// Resumes every parked continuation and cancels tracked tasks. Synchronous, so it runs even
    /// when the surrounding test task is already cancelled.
    func releaseParked() {
        let cancellations = lock.withLock {
            closed = true
            let actions = cancellation
            cancellation.removeAll()
            return actions
        }
        for cancel in cancellations { cancel() }
    }

    func disconnectAll() async {
        let disconnects = lock.withLock {
            closed = true
            let actions = disconnect
            disconnect.removeAll()
            return actions
        }
        for disconnect in disconnects { await disconnect() }
    }
}

func trackTestTask<Value: Sendable, Failure: Error>(_ task: Task<Value, Failure>) {
    DeterministicTestResources.onCancel { task.cancel() }
}

/// Broadcasts changes after the fixture has updated its state. Subscribe before
/// the first read so that registration or cancellation cannot be missed.
final class TestStateSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var subscribers: [UUID: AsyncStream<Void>.Continuation] = [:]

    func notify() {
        let listeners = lock.withLock { Array(subscribers.values) }
        for listener in listeners { listener.yield() }
    }

    func wait(until condition: @Sendable () async -> Bool) async throws {
        let (events, listener) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let id = UUID()
        lock.withLock { subscribers[id] = listener }
        defer {
            listener.finish()
            lock.withLock { _ = subscribers.removeValue(forKey: id) }
        }

        var iterator = events.makeAsyncIterator()
        while !Task.isCancelled {
            if await condition() { return }
            guard await iterator.next() != nil else { break }
        }
        throw CancellationError()
    }
}

@MainActor
func waitForObservedState(_ condition: () -> Bool) async throws {
    while !Task.isCancelled {
        let (changes, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        defer { signal.finish() }
        if withObservationTracking(condition, onChange: { signal.yield() }) { return }
        var iterator = changes.makeAsyncIterator()
        guard await iterator.next() != nil else { break }
    }
    throw CancellationError()
}

func waitForTestCancellation() async {
    let (events, signal) = AsyncStream<Void>.makeStream()
    defer { signal.finish() }
    var iterator = events.makeAsyncIterator()
    _ = await iterator.next()
}

/// Some fixtures deliberately model a transport that ignores caller
/// cancellation. The test scope can still release the transport on failure.
final class ParkedTestContinuation<Value: Sendable, Failure: Error>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Failure>?

    init(_ continuation: CheckedContinuation<Value, Failure>, onCleanup: Result<Value, Failure>) {
        self.continuation = continuation
        DeterministicTestResources.onCancel { self.resume(with: onCleanup) }
    }

    func resume(with result: Result<Value, Failure>) {
        let pending = lock.withLock {
            let pending = continuation
            continuation = nil
            return pending
        }
        pending?.resume(with: result)
    }

    func resume() where Value == Void { resume(with: .success(())) }
    func resume(throwing error: Failure) { resume(with: .failure(error)) }
}

func withParkedTestContinuation(
    isolation: isolated (any Actor)? = #isolation,
    _ install: (ParkedTestContinuation<Void, Never>) -> Void
) async {
    await withCheckedContinuation(isolation: isolation) {
        install(ParkedTestContinuation($0, onCleanup: .success(())))
    }
}

func withParkedTestThrowingContinuation<Value: Sendable>(
    isolation: isolated (any Actor)? = #isolation,
    _ install: (ParkedTestContinuation<Value, Error>) -> Void
) async throws -> Value {
    try await withCheckedThrowingContinuation(isolation: isolation) {
        install(ParkedTestContinuation($0, onCleanup: .failure(CancellationError())))
    }
}

@Suite(DeterministicTestScope())
private struct DeterministicTestScopeTests {
    @Test("Cleanup cancels tasks and releases parked continuations before disconnecting")
    func cleanupReleasesParkedTask() async throws {
        let resources = try #require(DeterministicTestResources.current)
        let (started, didStart) = AsyncStream<Void>.makeStream()
        let task = Task {
            try await withParkedTestThrowingContinuation { (_: ParkedTestContinuation<Void, Error>) in
                didStart.yield()
            }
        }
        trackTestTask(task)
        var starts = started.makeAsyncIterator()
        try #require(await starts.next() != nil)

        // Registered after the parked continuation, so it runs after that continuation's release.
        let released = ReleaseFlag()
        DeterministicTestResources.onCancel { released.set() }
        let (disconnected, didDisconnect) = AsyncStream<Bool>.makeStream()
        DeterministicTestResources.onDisconnect {
            didDisconnect.yield(task.isCancelled && released.isSet)
        }
        await resources.cleanUp()

        await #expect(throws: CancellationError.self) { try await task.value }
        var disconnects = disconnected.makeAsyncIterator()
        #expect(await disconnects.next() == true)
    }
}

private final class ReleaseFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
}
