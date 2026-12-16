import Foundation
import OSLog

protocol RemoteSessionDriving: TVDriver {
    var brand: TVBrand { get }
    func supports(_ brand: TVBrand) -> Bool
    func connect(
        addressText: String,
        onWaitingForApproval: @escaping @Sendable @MainActor () async -> Void
    ) async throws -> ConnectedTV
    func connect(
        to target: TVConnectionTarget,
        onWaitingForApproval: @escaping @Sendable @MainActor () async -> Void
    ) async throws -> ConnectedTV
    func forget(addressText: String) async throws
    func forget(addressText: String, reportedDeviceID: String?, brand: TVBrand) async throws
    /// Deletes one saved credential without requiring the active transport to disconnect.
    func removeCredential(addressText: String, reportedDeviceID: String?, brand: TVBrand) async throws
    func submitPairingCode(_ code: String) async throws
}

extension RemoteSessionDriving {
    var brand: TVBrand { .samsung }

    func connect(
        to target: TVConnectionTarget,
        onWaitingForApproval: @escaping @Sendable @MainActor () async -> Void
    ) async throws -> ConnectedTV {
        let television = try await connect(
            addressText: target.address.rawValue,
            onWaitingForApproval: onWaitingForApproval
        )
        do {
            try target.validateConnectedIdentity(television)
        } catch {
            await disconnect()
            throw error
        }
        return television.applyingDiscoveryMetadata(from: target)
    }

    func forget(addressText: String, reportedDeviceID: String?, brand: TVBrand) async throws {
        try await forget(addressText: addressText)
    }

    /// Refuses to infer that an existing forget operation is safe for an active transport.
    func removeCredential(
        addressText: String,
        reportedDeviceID: String?,
        brand: TVBrand
    ) async throws {
        throw RemoteCredentialRemovalError.unsupported
    }

    func supports(_ brand: TVBrand) -> Bool {
        brand == self.brand
    }

    func submitPairingCode(_ code: String) async throws {
        throw TVSessionDriverError.pairingCodeNotExpected
    }
}

extension SamsungPairingCoordinator: RemoteSessionDriving {
    nonisolated var brand: TVBrand { .samsung }

    func connect(
        addressText: String,
        onWaitingForApproval: @escaping @Sendable @MainActor () async -> Void
    ) async throws -> ConnectedTV {
        try await pair(
            addressText: addressText,
            onWaitingForApproval: onWaitingForApproval
        )
    }

    func connect(
        to target: TVConnectionTarget,
        onWaitingForApproval: @escaping @Sendable @MainActor () async -> Void
    ) async throws -> ConnectedTV {
        guard target.brand == .samsung,
            target.controlPort == nil || target.controlPort == 8002
        else {
            throw SamsungPairingCoordinatorError.unsupportedTokenAuthentication
        }
        // Keep the advertised name and discovery identity so the saved TV is
        // recognizable and can be rediscovered after its address changes.
        return try await pair(
            target: target,
            onWaitingForApproval: onWaitingForApproval
        ).applyingDiscoveryMetadata(from: target)
    }

    /// The public composition uses this concrete witness; never discard the saved stable identity.
    func forget(addressText: String, reportedDeviceID: String?, brand: TVBrand) async throws {
        guard brand == .samsung else { throw RemoteCredentialRemovalError.unsupported }
        try await forget(addressText: addressText, reportedDeviceID: reportedDeviceID)
    }

    /// Bridges the generic session boundary to Samsung's non-destructive credential API.
    func removeCredential(
        addressText: String,
        reportedDeviceID: String?,
        brand: TVBrand
    ) async throws {
        guard brand == .samsung else { throw RemoteCredentialRemovalError.unsupported }
        try await removeCredential(
            addressText: addressText,
            reportedDeviceID: reportedDeviceID
        )
    }
}

protocol RemoteSessionClock: Sendable {
    func sleep(for duration: Duration) async throws
}

struct ContinuousRemoteSessionClock: RemoteSessionClock {
    func sleep(for duration: Duration) async throws {
        try await Task.sleep(for: duration)
    }
}

struct RemoteSessionConfiguration: Equatable, Sendable {
    let connectionTimeout: Duration
    let pairingTimeout: Duration
    let commandTimeout: Duration
    let disconnectTimeout: Duration
    let pairingRemovalTimeout: Duration
    let reconnectDelays: [Duration]
    let repeatsLastReconnectDelay: Bool
    let healthCheckInterval: Duration?
    let healthCheckTimeout: Duration
    let healthCheckRetryDelay: Duration
    let healthFailureThreshold: Int
    let networkLossGracePeriod: Duration

    static let production = RemoteSessionConfiguration(
        connectionTimeout: .seconds(12),
        pairingTimeout: .seconds(60),
        commandTimeout: .seconds(3),
        disconnectTimeout: .seconds(2),
        pairingRemovalTimeout: .seconds(3),
        reconnectDelays: [.milliseconds(250), .seconds(1), .seconds(2), .seconds(5), .seconds(10)],
        repeatsLastReconnectDelay: false,
        healthCheckInterval: .seconds(15),
        healthCheckTimeout: .seconds(16),
        healthCheckRetryDelay: .seconds(3),
        healthFailureThreshold: 2,
        networkLossGracePeriod: .seconds(2)
    )
}

enum RemoteSessionControllerError: Error, Equatable, Sendable {
    case notConnected
    case timedOut(RemoteSessionOperation)

    var operation: RemoteSessionOperation {
        switch self {
        case .notConnected:
            .send
        case .timedOut(let operation):
            operation
        }
    }
}

enum RemoteCredentialRemovalError: Error, Equatable, Sendable {
    case unsupported
}

/// Owns the single driver session, lifecycle cancellation, health checks, and reconnect policy.
actor RemoteSessionController {
    private static let peerProbeTimeout: Duration = .seconds(3)
    private static let observationTimeout: Duration = .seconds(3)
    private static let logger = Logger(
        subsystem: "com.shimizutechnology.hafaremote",
        category: "RemoteSession"
    )

    private(set) var state: RemoteSessionState

    private let driver: any RemoteSessionDriving
    private let clock: any RemoteSessionClock
    private let configuration: RemoteSessionConfiguration
    // Keeps a cancellation-hostile transport write exclusive until it actually returns.
    private let commandSerializer = RemoteSessionCommandSerializer()
    private nonisolated let writeQueue: RemoteSessionWriteQueue
    private nonisolated let commandNow: @Sendable () -> ContinuousClock.Instant
    private nonisolated let onWriteEnqueued: (@Sendable () -> Void)?

    nonisolated var writeScope: RemoteSessionWriteQueue.Scope? { writeQueue.scope }
    nonisolated var waitingWriteCount: Int { writeQueue.waitingCount }

    private var isForeground = true
    private var lastNetworkReachability: Bool?
    private var targetAddressText: String?
    private var connectionTarget: TVConnectionTarget?
    /// A TV turned off from this app stays remembered without reconnecting now;
    /// the next foreground return tries it again so the remote is ready.
    private var poweredOffTarget: (addressText: String, target: TVConnectionTarget?)?
    private var pendingPowerOff: PowerOffIntent?
    private var generation: UUID
    private var reconnectAttempt = 0

    private var connectionID: UUID?
    private var connectionTask: Task<ConnectedTV, Error>?
    private var driverTeardownID: UUID?
    private var driverTeardownTask: Task<Void, Never>?
    private var recoveryAfterDriverTeardown: (generation: UUID, activityStartedAt: ContinuousClock.Instant)?
    private var pairingRemovalID: UUID?
    private var pairingRemovalWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var reconnectTask: Task<Void, Never>?
    private var healthScheduleTask: Task<Void, Never>?
    private var healthProbeID: UUID?
    private var healthProbeTask: Task<TVSessionObservation?, Error>?
    private var observationTask: Task<Void, Never>?
    private var peerLiveness: TVPeerLiveness?
    private var peerCloseTask: Task<Void, Never>?
    private var peerProbeTask: Task<Void, Never>?
    private var observationPollTask: Task<Void, Never>?
    private var observationRefreshID: UUID?
    private var consecutiveHealthFailures = 0
    private var networkLossTask: Task<Void, Never>?
    private var commandTasks: [UUID: Task<Void, Error>] = [:]
    private var convenienceTasks: [UUID: Task<TVConvenienceResponse, Error>] = [:]
    private var stateRequestID = UUID()
    private var publishedStateRequestID: UUID?
    private var publishedStateGeneration: UUID?
    private var publishedStateProducedAt: ContinuousClock.Instant = .now
    private var publishedActivityStartedAt: ContinuousClock.Instant = .now
    private var failedSamsungPairingTarget: TVConnectionTarget?
    private var stateUpdateContinuations: [UUID: AsyncStream<RemoteSessionStateUpdate>.Continuation] = [:]
    private var stateContinuations: [UUID: AsyncStream<RemoteSessionState>.Continuation] = [:]

    private struct PowerOffIntent {
        let generation: UUID
        var isWriting = false
    }

    private var powerOffWriteGeneration: UUID? {
        pendingPowerOff?.isWriting == true ? pendingPowerOff?.generation : nil
    }

    private struct ObservationRefresh: Sendable {
        let generation: UUID
        let id: UUID?
        let deviceKey: String
    }

    init(
        driver: any RemoteSessionDriving,
        clock: any RemoteSessionClock = ContinuousRemoteSessionClock(),
        configuration: RemoteSessionConfiguration = .production,
        initialState: RemoteSessionState = .idle,
        commandNow: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
        onWriteEnqueued: (@Sendable () -> Void)? = nil
    ) {
        self.driver = driver
        self.clock = clock
        self.configuration = configuration
        self.commandNow = commandNow
        self.onWriteEnqueued = onWriteEnqueued
        let initialGeneration = UUID()
        generation = initialGeneration
        let scope: RemoteSessionWriteQueue.Scope?
        if case .connected(let tv) = initialState {
            scope = .init(generation: initialGeneration, deviceKey: tv.stableDeviceKey)
        } else {
            scope = nil
        }
        writeQueue = RemoteSessionWriteQueue(scope: scope)
        state = initialState
        publishedStateRequestID = stateRequestID
        publishedStateGeneration = generation
        publishedStateProducedAt = .now
    }

    deinit {
        peerCloseTask?.cancel()
        peerProbeTask?.cancel()
        observationPollTask?.cancel()
        observationTask?.cancel()
        healthScheduleTask?.cancel()
        healthProbeTask?.cancel()
        networkLossTask?.cancel()
        reconnectTask?.cancel()
        for continuation in stateContinuations.values { continuation.finish() }
        for continuation in stateUpdateContinuations.values { continuation.finish() }
    }

    func states() -> AsyncStream<RemoteSessionState> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<RemoteSessionState>.makeStream()
        stateContinuations[id] = continuation
        continuation.yield(state)
        continuation.onTermination = { [weak self] _ in
            Task {
                await self?.removeStateContinuation(id)
            }
        }
        return stream
    }

    func stateUpdates() -> AsyncStream<RemoteSessionStateUpdate> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<RemoteSessionStateUpdate>.makeStream()
        stateUpdateContinuations[id] = continuation
        continuation.yield(currentStateUpdate())
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeStateUpdateContinuation(id) }
        }
        return stream
    }

    func ownsStateUpdate(_ update: RemoteSessionStateUpdate) -> Bool {
        guard update.requestID == stateRequestID, update.generation == generation else { return false }
        if case .connected = update.state {
            guard case .connected = state else { return false }
            return update.writeScope == writeScope && peerLiveness?.isClosed != true
        }
        return true
    }

    func producerOwnership() -> RemoteSessionProducerOwnership {
        RemoteSessionProducerOwnership(requestID: stateRequestID, snapshot: currentStateUpdate())
    }

    private func currentStateUpdate() -> RemoteSessionStateUpdate {
        RemoteSessionStateUpdate(
            state: state, failedSamsungPairingTarget: failedSamsungPairingTarget,
            requestID: publishedStateRequestID ?? stateRequestID,
            generation: publishedStateGeneration ?? generation, writeScope: writeScope,
            producedAt: publishedStateProducedAt,
            activityStartedAt: publishedActivityStartedAt)
    }

    private func removeStateUpdateContinuation(_ id: UUID) { stateUpdateContinuations[id] = nil }

    func connect(
        to addressText: String, requestID: UUID = UUID(), activityStartedAt: ContinuousClock.Instant = .now
    ) async {
        await beginConnection(
            to: addressText, target: nil, requestID: requestID, activityStartedAt: activityStartedAt)
    }

    func connect(
        to target: TVConnectionTarget, requestID: UUID = UUID(),
        activityStartedAt: ContinuousClock.Instant = .now
    ) async {
        guard !Task.isCancelled else { return }
        guard TVDistributionPolicy.current.permits(target.brand), driver.supports(target.brand) else {
            stateRequestID = requestID
            generation = UUID()
            let requestedGeneration = generation
            poweredOffTarget = nil
            targetAddressText = nil
            connectionTarget = nil
            reconnectAttempt = 0
            await cancelInFlightWork()
            guard generation == requestedGeneration else { return }
            await disconnectDriverWithinLimit()
            guard generation == requestedGeneration else { return }
            transition(to: .unsupported, activityStartedAt: activityStartedAt)
            return
        }
        await beginConnection(
            to: target.address.rawValue, target: target, requestID: requestID,
            activityStartedAt: activityStartedAt)
    }

    private func beginConnection(
        to addressText: String,
        target: TVConnectionTarget?,
        requestID: UUID,
        activityStartedAt: ContinuousClock.Instant
    ) async {
        do {
            try await waitForPairingRemoval()
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled else { return }
            generation = UUID()
            stateRequestID = requestID
            transition(to: .failed(.timedOut(.forgetPairing)), activityStartedAt: activityStartedAt)
            return
        }
        guard !Task.isCancelled else { return }
        generation = UUID()
        stateRequestID = requestID
        let requestedGeneration = generation
        poweredOffTarget = nil
        targetAddressText = addressText
        connectionTarget = target
        reconnectAttempt = 0
        await cancelInFlightWork()
        guard generation == requestedGeneration else { return }
        await disconnectDriverWithinLimit()
        guard generation == requestedGeneration else { return }
        guard isForeground else {
            transition(to: .offline, activityStartedAt: activityStartedAt)
            return
        }
        await attemptConnection(
            generation: requestedGeneration, isReconnect: false, activityStartedAt: activityStartedAt)
    }

    /// Called synchronously by a UI activation, before creating any command task.
    @discardableResult
    nonisolated func submitInput(
        _ command: RemoteCommand, scope: RemoteSessionWriteQueue.Scope, lifetime: RemoteInputLifetime? = nil,
        startedAt: ContinuousClock.Instant? = nil,
        completion: @escaping @Sendable (Result<Void, Error>) -> Void = { _ in }
    ) -> Bool {
        enqueue(
            scope: scope, lifetime: lifetime, startedAt: startedAt ?? commandNow(), completion: completion
        ) {
            [weak self] entry in
            guard let self else { throw CancellationError() }
            try await self.writeCommand(command, entry: entry)
        } != nil
    }

    private nonisolated func enqueue(
        scope: RemoteSessionWriteQueue.Scope, lifetime: RemoteInputLifetime? = nil,
        startedAt: ContinuousClock.Instant,
        completion: @escaping @Sendable (Result<Void, Error>) -> Void = { _ in },
        _ run: @escaping @Sendable (RemoteSessionWriteQueue.Entry) async throws -> Void
    ) -> RemoteSessionWriteQueue.Entry? {
        guard
            let admission = writeQueue.append(
                scope: scope, lifetime: lifetime, startedAt: startedAt, run: run, completion: completion)
        else { return nil }
        onWriteEnqueued?()
        if admission.startDrain { Task { await drainWrites() } }
        return admission.entry
    }

    private func drainWrites() async {
        while let entry = writeQueue.next() {
            let task = Task { try await entry.run(entry) }
            entry.install(task)
            writeQueue.finish(entry, outcome: await task.result)
        }
        if peerLiveness == nil { startHealthChecks(generation: generation) }
    }

    private func requireWriteScope(_ expectedDeviceKey: String?) throws -> RemoteSessionWriteQueue.Scope {
        try Task.checkCancellation()
        guard case .connected(let tv) = state, isForeground,
            expectedDeviceKey == nil || expectedDeviceKey == tv.stableDeviceKey
        else {
            if expectedDeviceKey != nil { throw TVConvenienceError.wrongTV }
            throw RemoteSessionControllerError.notConnected
        }
        guard peerLiveness?.isClosed != true, let scope = writeScope, scope.generation == generation else {
            throw RemoteSessionControllerError.notConnected
        }
        return scope
    }

    private func queueWrite(
        scope: RemoteSessionWriteQueue.Scope, startedAt: ContinuousClock.Instant,
        _ run: @escaping @Sendable (RemoteSessionWriteQueue.Entry) async throws -> Void
    ) async throws {
        try Task.checkCancellation()
        guard let entry = enqueue(scope: scope, startedAt: startedAt, run) else { throw CancellationError() }
        let queue = writeQueue
        try await withTaskCancellationHandler {
            try await entry.wait()
        } onCancel: {
            queue.cancel(entry)
        }
        try Task.checkCancellation()
    }

    func send(
        _ command: RemoteCommand, expectedDeviceKey: String? = nil,
        activityStartedAt: ContinuousClock.Instant? = nil
    ) async throws {
        let scope = try requireWriteScope(expectedDeviceKey)
        try await queueWrite(scope: scope, startedAt: activityStartedAt ?? commandNow()) {
            [weak self] entry in
            guard let self else { throw CancellationError() }
            try await self.writeCommand(command, entry: entry)
        }
    }

    private func writeCommand(
        _ command: RemoteCommand, entry: RemoteSessionWriteQueue.Entry, completesPowerOff: Bool = false
    ) async throws {
        try await performSend(entry, completesPowerOff: completesPowerOff) { [weak self] in
            guard let self else { throw CancellationError() }
            try await self.checkCommandCapability(command)
            try await self.driver.send(command)
        }
    }

    private func checkCommandCapability(_ command: RemoteCommand) throws {
        guard case .connected(let television) = state,
            television.capabilities.contains(command.requiredCapability)
        else { throw TVDriverError.unsupportedCommand }
    }

    func sendText(
        _ input: RemoteTextInput, expectedDeviceKey: String? = nil,
        activityStartedAt: ContinuousClock.Instant? = nil
    ) async throws {
        let scope = try requireWriteScope(expectedDeviceKey)
        try await queueWrite(scope: scope, startedAt: activityStartedAt ?? commandNow()) {
            [weak self] entry in
            guard let self else { throw CancellationError() }
            try await self.performSend(entry) { try await self.driver.sendText(input) }
        }
    }

    func convenience(
        _ request: TVConvenienceRequest, expectedDeviceKey: String
    ) async throws -> TVConvenienceResponse {
        let scope = try requireWriteScope(expectedDeviceKey)
        // Input selection can require two fresh metadata reads before the write.
        let transactionTimeout: Duration? =
            if case .selectInput = request { .seconds(10) } else { nil }
        let scheduleWrite: TVConvenienceWriteScheduler = { [weak self] _, write in
            guard let self else { throw CancellationError() }
            let box = TVConvenienceResultBox()
            try await self.queueWrite(scope: scope, startedAt: self.commandNow()) { entry in
                try await self.performSend(
                    entry, isConvenienceRequest: true, transactionTimeout: transactionTimeout
                ) {
                    let response = try await write()
                    await box.store(response)
                }
            }
            return try await box.value()
        }
        let requestID = UUID()
        let driver = driver
        let clock = clock
        let task = Task {
            try Task.checkCancellation()
            if request.changesTVState {
                return try await driver.convenience(request, scheduleWrite: scheduleWrite)
            }
            do {
                // Samsung's app query bounds its response wait after its scheduled frame.
                // Sony's app catalog is local.
                if request == .apps {
                    return try await driver.convenience(request, scheduleWrite: scheduleWrite)
                }
                return try await RemoteSessionTimeout.run(
                    operation: .send, timeout: .seconds(10), clock: clock
                ) {
                    try await driver.convenience(request, scheduleWrite: scheduleWrite)
                }
            } catch is RemoteSessionControllerError {
                throw TVConvenienceError.timedOut
            } catch let error as SamsungConnectionError where request == .apps {
                // Preserve the outbound frame's transport failure after the write owner handles recovery.
                throw error
            } catch let error as TVConvenienceError {
                throw error
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw TVConvenienceError.unavailable
            }
        }
        convenienceTasks[requestID] = task
        defer { convenienceTasks[requestID] = nil }
        let response: TVConvenienceResponse
        do {
            response = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
        } catch {
            try Task.checkCancellation()
            throw error
        }
        try Task.checkCancellation()
        guard writeScope == scope else { throw CancellationError() }
        await refreshObservation()
        guard generation == scope.generation else { throw CancellationError() }
        return response
    }

    /// Refreshes optional power evidence after an explicit action without claiming success.
    func refreshObservation() async {
        guard let refresh = beginObservationRefresh(generation: generation) else { return }
        let observation = await Self.readObservation(driver: driver, clock: clock, refresh: refresh)
        finishObservationRefresh(observation, refresh: refresh)
    }

    private func beginObservationRefresh(generation requestedGeneration: UUID) -> ObservationRefresh? {
        guard generation == requestedGeneration, !Task.isCancelled else { return nil }
        guard case .connected(let television) = state, peerLiveness?.isClosed != true else { return nil }
        let refreshID = peerLiveness.map { _ in UUID() }
        if let refreshID { observationRefreshID = refreshID }
        return ObservationRefresh(
            generation: requestedGeneration, id: refreshID, deviceKey: television.stableDeviceKey)
    }

    private static func readObservation(
        driver: any RemoteSessionDriving, clock: any RemoteSessionClock, refresh: ObservationRefresh
    ) async -> TVSessionObservation? {
        do {
            return try await RemoteSessionTimeout.run(
                operation: .healthCheck, timeout: observationTimeout, clock: clock
            ) { try await driver.sessionObservation() }
        } catch {
            return TVSessionObservation(stableDeviceKey: refresh.deviceKey, powerState: .unknown)
        }
    }

    private func finishObservationRefresh(_ observation: TVSessionObservation?, refresh: ObservationRefresh) {
        guard !Task.isCancelled, refresh.id == nil || observationRefreshID == refresh.id else { return }
        if let observation { applyObservation(observation, generation: refresh.generation) }
    }

    func submitPairingCode(_ code: String) async throws {
        try await driver.submitPairingCode(code)
    }

    private func performSend(
        _ entry: RemoteSessionWriteQueue.Entry,
        isConvenienceRequest: Bool = false,
        completesPowerOff: Bool = false,
        transactionTimeout: Duration? = nil,
        _ operation: @escaping @Sendable () async throws -> Void
    ) async throws {
        let commandGeneration = entry.scope.generation
        let activityStartedAt = entry.startedAt
        guard writeScope == entry.scope, generation == commandGeneration, peerLiveness?.isClosed != true
        else {
            throw CancellationError()
        }

        let commandID = UUID()
        let clock = clock
        let timeout = transactionTimeout ?? configuration.commandTimeout
        let execution = RemoteSessionCommandExecution()
        let task = Task {
            let remainingAge = try entry.check(now: commandNow())
            try await RemoteSessionTimeout.runWithExtendableDeadline(
                operation: .send, initialTimeout: remainingAge, clock: clock,
                expireBeforeWriting: { execution.expireBeforeWriting() }
            ) { [self] armWriteDeadline in
                if await peerLiveness == nil { await pauseHealthChecksForCommand() }
                let invalidatesConnection = await driver.cancellationInvalidatesConnection()
                try await commandSerializer.perform {
                    try await executeWrite(
                        entry, execution: execution, invalidatesConnection: invalidatesConnection,
                        completesPowerOff: completesPowerOff, checkAgeAtWrite: transactionTimeout == nil
                    ) {
                        armWriteDeadline(timeout)
                        try await operation()
                    }
                }
            }
        }
        commandTasks[commandID] = task

        let result = await withTaskCancellationHandler {
            await task.result
        } onCancel: {
            task.cancel()
        }
        do {
            try result.get()
            commandTasks[commandID] = nil
            // A completed power-off write still needs to commit its shutdown intent.
            if !completesPowerOff { try Task.checkCancellation() }
            if writeScope == entry.scope, peerLiveness == nil {
                consecutiveHealthFailures = 0
            }
        } catch {
            commandTasks[commandID] = nil
            if error is TVConvenienceError { throw error }
            // A rejected optional request does not establish that ordinary TV controls are unavailable.
            #if !HAFA_PUBLIC_BUILD
                if isConvenienceRequest, error is VizioProtocolError { throw TVConvenienceError.unavailable }
            #endif
            // The deadline before the write slot and a released/expired input say nothing about the socket.
            if error is RemoteSessionPreWriteDrop {
                if isConvenienceRequest { throw TVConvenienceError.requestExpired }
                throw CancellationError()
            }
            if !execution.hasBegun {
                throw CancellationError()
            }
            let wasCancelled = Task.isCancelled || error is CancellationError
            if !wasCancelled,
                error as? TVDriverError == .unsupportedCommand
                    || error as? TVDriverError == .unsupportedTextInput
            {
                // A local capability rejection says nothing about transport health.
                throw error
            }
            if generation == commandGeneration, powerOffWriteGeneration == commandGeneration,
                peerLiveness?.isClosed == true
            {
                // The power-off write owns the outcome of this close until its result is known.
                if wasCancelled { throw CancellationError() }
                throw error
            }
            if wasCancelled, execution.invalidatesConnectionOnCancel, writeScope == entry.scope,
                isForeground
            {
                // This driver can close its connection when a write is cancelled.
                // Preserve no connected claim for that generation's uncertain transport.
                transition(to: .offline, activityStartedAt: activityStartedAt)
                transitionToPendingReconnectIfAvailable(
                    generation: commandGeneration, activityStartedAt: activityStartedAt)
                await disconnectDriverWithinLimit()
                if generation == commandGeneration {
                    scheduleReconnect(generation: commandGeneration, activityStartedAt: activityStartedAt)
                }
            }
            if writeScope == entry.scope, !wasCancelled {
                let shouldReconnect: Bool
                if let timeoutError = error as? RemoteSessionControllerError {
                    transition(
                        to: .failed(.timedOut(timeoutError.operation)), activityStartedAt: activityStartedAt)
                    shouldReconnect = true
                } else if Self.isOfflineError(error) {
                    transition(to: .offline, activityStartedAt: activityStartedAt)
                    shouldReconnect = true
                } else {
                    transition(to: .failed(.unexpected), activityStartedAt: activityStartedAt)
                    shouldReconnect = false
                }
                if shouldReconnect {
                    transitionToPendingReconnectIfAvailable(
                        generation: commandGeneration, activityStartedAt: activityStartedAt)
                    await disconnectDriverWithinLimit()
                    guard generation == commandGeneration else { throw error }
                    scheduleReconnect(generation: commandGeneration, activityStartedAt: activityStartedAt)
                }
            }
            if wasCancelled {
                throw CancellationError()
            }
            throw error
        }
    }

    private func executeWrite(
        _ entry: RemoteSessionWriteQueue.Entry, execution: RemoteSessionCommandExecution,
        invalidatesConnection: Bool, completesPowerOff: Bool, checkAgeAtWrite: Bool,
        _ operation: () async throws -> Void
    ) async throws {
        try entry.check(now: commandNow())
        guard generation == entry.scope.generation, writeScope == entry.scope, isForeground,
            peerLiveness?.isClosed != true
        else { throw CancellationError() }
        try execution.begin(invalidatesConnection: invalidatesConnection)
        if completesPowerOff {
            // Earlier writes still own recovery while a power-off waits for its turn.
            pendingPowerOff?.isWriting = true
        }
        let commandNow = commandNow
        let queue = writeQueue
        let authorize: @Sendable () throws -> Void = {
            // A multi-request transaction already passed the age check before its first GET.
            try queue.beganWriting(entry, checkAgeAt: checkAgeAtWrite ? commandNow() : nil)
        }
        try await RemoteCommandWriteContext.$authorize.withValue(authorize, operation: operation)
    }

    func powerOffAndDisconnect(expectedDeviceKey: String, activityStartedAt: ContinuousClock.Instant? = nil)
        async throws -> Bool
    {
        // A write's age starts on the same clock that later checks it.
        let activityStartedAt = activityStartedAt ?? commandNow()
        let scope = try requireWriteScope(expectedDeviceKey)
        let ownerGeneration = scope.generation
        let teardownGeneration = UUID()
        guard pendingPowerOff?.generation != ownerGeneration else { throw CancellationError() }
        pendingPowerOff = PowerOffIntent(generation: ownerGeneration)
        do {
            try await queueWrite(scope: scope, startedAt: activityStartedAt) { [weak self] entry in
                guard let self else { throw CancellationError() }
                try await self.writeCommand(.powerOff, entry: entry, completesPowerOff: true)
                try await self.finishPowerOff(entry, teardownGeneration: teardownGeneration)
            }
        } catch {
            if pendingPowerOff?.generation == ownerGeneration { pendingPowerOff = nil }
            if let peerLiveness, peerLiveness.isClosed {
                confirmPeerLoss(socketGeneration: peerLiveness.generation, sessionGeneration: ownerGeneration)
            }
            throw error
        }
        return generation == teardownGeneration
    }

    private func finishPowerOff(_ entry: RemoteSessionWriteQueue.Entry, teardownGeneration: UUID) async throws
    {
        guard generation == entry.scope.generation, writeScope == entry.scope else {
            throw CancellationError()
        }
        pendingPowerOff = nil
        generation = teardownGeneration
        poweredOffTarget = targetAddressText.map { ($0, connectionTarget) }
        targetAddressText = nil
        connectionTarget = nil
        reconnectAttempt = 0
        let drain = cancelSessionWork(exceptWrite: entry)
        await drain()
        guard generation == teardownGeneration else { return }
        transition(to: .idle, activityStartedAt: entry.startedAt)
        await disconnectDriverWithinLimit()
    }

    func disconnect() async {
        let activityStartedAt = ContinuousClock.now
        generation = UUID()
        let requestedGeneration = generation
        poweredOffTarget = nil
        targetAddressText = nil
        connectionTarget = nil
        reconnectAttempt = 0
        await cancelInFlightWork()
        guard generation == requestedGeneration else { return }
        transition(to: .idle, activityStartedAt: activityStartedAt)
        await disconnectDriverWithinLimit()
    }

    func forgetPairing(
        for addressText: String,
        reportedDeviceID: String? = nil,
        brand: TVBrand = .samsung,
        samsungRepairRequestID: UUID? = nil
    ) async throws {
        guard TVDistributionPolicy.current.permits(brand) else {
            throw RemoteCredentialRemovalError.unsupported
        }
        let activityStartedAt = ContinuousClock.now
        try await waitForPairingRemoval()
        try Task.checkCancellation()
        let repairTarget: TVConnectionTarget?
        let credentialID: String?
        if let samsungRepairRequestID {
            guard brand == .samsung, stateRequestID == samsungRepairRequestID,
                publishedStateGeneration == generation, let target = failedSamsungPairingTarget,
                target.address.rawValue == addressText, let verifiedID = target.expectedDiscoveredDeviceID
            else { throw CancellationError() }
            repairTarget = target
            credentialID = verifiedID
        } else {
            repairTarget = nil
            credentialID = reportedDeviceID
        }
        let removalID = UUID()
        pairingRemovalID = removalID

        generation = UUID()
        let removalGeneration = generation
        poweredOffTarget = nil
        targetAddressText = nil
        connectionTarget = nil
        reconnectAttempt = 0
        transition(to: .idle, activityStartedAt: activityStartedAt)
        await cancelInFlightWork()
        let didFinishTeardown = await disconnectDriverWithinLimit()
        if Task.isCancelled {
            finishPairingRemoval(id: removalID)
            throw CancellationError()
        }
        guard didFinishTeardown else {
            finishPairingRemoval(id: removalID)
            if generation == removalGeneration {
                transition(to: .failed(.timedOut(.disconnect)), activityStartedAt: activityStartedAt)
            }
            throw RemoteSessionControllerError.timedOut(.disconnect)
        }
        let driver = driver
        let clock = clock
        let timeout = configuration.pairingRemovalTimeout
        let driverTask = Task {
            try await driver.forget(
                addressText: addressText,
                reportedDeviceID: credentialID,
                brand: brand
            )
        }
        Task { [weak self] in
            _ = await driverTask.result
            await self?.finishPairingRemoval(id: removalID)
        }

        do {
            try await withTaskCancellationHandler {
                try await RemoteSessionTimeout.run(
                    operation: .forgetPairing,
                    timeout: timeout,
                    clock: clock
                ) {
                    try await driverTask.value
                }
            } onCancel: {
                driverTask.cancel()
            }
            finishPairingRemoval(id: removalID)
            try Task.checkCancellation()
        } catch {
            let removalIsStillRunning =
                Task.isCancelled || error is CancellationError
                || error as? RemoteSessionControllerError == .timedOut(.forgetPairing)
            if removalIsStillRunning {
                driverTask.cancel()
            } else {
                finishPairingRemoval(id: removalID)
            }
            if generation == removalGeneration,
                !Task.isCancelled,
                !(error is CancellationError)
            {
                if let timeoutError = error as? RemoteSessionControllerError {
                    transition(
                        to: .failed(.timedOut(timeoutError.operation)), activityStartedAt: activityStartedAt,
                        samsungRepairTarget: timeoutError.operation == .forgetPairing ? repairTarget : nil)
                } else {
                    transition(to: .failed(.unexpected), activityStartedAt: activityStartedAt)
                }
            }
            if Task.isCancelled || error is CancellationError {
                throw CancellationError()
            }
            throw error
        }
    }

    /// Removes one saved credential without changing the active session projection or transport.
    func removePairingCredential(
        for addressText: String,
        reportedDeviceID: String? = nil,
        brand: TVBrand = .samsung
    ) async throws {
        guard TVDistributionPolicy.current.permits(brand) else {
            throw RemoteCredentialRemovalError.unsupported
        }
        try await waitForPairingRemoval()
        try Task.checkCancellation()
        let removalID = UUID()
        pairingRemovalID = removalID

        let driver = driver
        let clock = clock
        let timeout = configuration.pairingRemovalTimeout
        let driverTask = Task {
            try await driver.removeCredential(
                addressText: addressText,
                reportedDeviceID: reportedDeviceID,
                brand: brand
            )
        }
        Task { [weak self] in
            _ = await driverTask.result
            await self?.finishPairingRemoval(id: removalID)
        }

        do {
            try await withTaskCancellationHandler {
                try await RemoteSessionTimeout.run(
                    operation: .forgetPairing,
                    timeout: timeout,
                    clock: clock
                ) {
                    try await driverTask.value
                }
            } onCancel: {
                driverTask.cancel()
            }
            finishPairingRemoval(id: removalID)
            try Task.checkCancellation()
        } catch {
            let removalIsStillRunning =
                Task.isCancelled || error is CancellationError
                || error as? RemoteSessionControllerError == .timedOut(.forgetPairing)
            if removalIsStillRunning {
                driverTask.cancel()
            } else {
                finishPairingRemoval(id: removalID)
            }
            if Task.isCancelled || error is CancellationError {
                throw CancellationError()
            }
            throw error
        }
    }

    private func waitForPairingRemoval() async throws {
        while pairingRemovalID != nil {
            let clock = clock
            let timeout = configuration.pairingRemovalTimeout
            try await RemoteSessionTimeout.run(
                operation: .forgetPairing,
                timeout: timeout,
                clock: clock
            ) { [weak self] in
                await self?.waitForActivePairingRemoval()
            }
        }
    }

    private func waitForActivePairingRemoval() async {
        let waiterID = UUID()
        let owner = self
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if pairingRemovalID == nil || Task.isCancelled {
                    continuation.resume()
                } else {
                    pairingRemovalWaiters[waiterID] = continuation
                }
            }
        } onCancel: {
            Task {
                await owner.cancelPairingRemovalWaiter(id: waiterID)
            }
        }
    }

    private func cancelPairingRemovalWaiter(id: UUID) {
        pairingRemovalWaiters.removeValue(forKey: id)?.resume()
    }

    private func finishPairingRemoval(id: UUID) {
        guard pairingRemovalID == id else { return }
        pairingRemovalID = nil
        let waiters = pairingRemovalWaiters.values
        pairingRemovalWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }

    func applicationDidEnterBackground(activityStartedAt: ContinuousClock.Instant = .now) {
        guard isForeground else { return }
        isForeground = false
        generation = UUID()
        let drain = cancelSessionWork()
        transition(to: targetAddressText != nil ? .offline : .idle, activityStartedAt: activityStartedAt)
        beginDriverTeardownIfNeeded(after: drain)
    }

    func applicationWillEnterForeground(activityStartedAt: ContinuousClock.Instant = .now) {
        guard !isForeground else { return }
        isForeground = true
        if targetAddressText == nil, let poweredOffTarget {
            self.poweredOffTarget = nil
            targetAddressText = poweredOffTarget.addressText
            connectionTarget = poweredOffTarget.target
        }
        guard targetAddressText != nil else { return }
        generation = UUID()
        let requestedGeneration = generation
        reconnectAttempt = 0
        transition(to: .reconnecting(attempt: 1), activityStartedAt: activityStartedAt)
        reconnectTask = Task { [weak self] in
            await self?.attemptConnection(
                generation: requestedGeneration, isReconnect: true, activityStartedAt: activityStartedAt)
        }
    }

    func networkReachabilityChanged(isReachable: Bool, activityStartedAt: ContinuousClock.Instant = .now)
        async
    {
        let previous = lastNetworkReachability
        lastNetworkReachability = isReachable
        guard previous != isReachable else { return }
        // A path hint must not replace an in-flight handshake or entered PIN.
        // Its bounded transport operation will report actual connection failure.
        guard connectionTask == nil else { return }

        if !isReachable {
            guard targetAddressText != nil else { return }
            if case .connected = state {
                scheduleNetworkLossConfirmation(generation: generation, activityStartedAt: activityStartedAt)
                return
            }
            generation = UUID()
            let requestedGeneration = generation
            await cancelInFlightWork()
            guard generation == requestedGeneration else { return }
            transition(to: .offline, activityStartedAt: activityStartedAt)
            await disconnectDriverWithinLimit()
            return
        }

        guard previous == false, isForeground, targetAddressText != nil else { return }
        let networkLossTask = networkLossTask
        let previousGeneration = generation
        self.networkLossTask = nil
        networkLossTask?.cancel()
        _ = await networkLossTask?.result
        guard generation == previousGeneration, isForeground, lastNetworkReachability == true,
            connectionTask == nil
        else { return }
        if case .connected = state {
            return
        }
        generation = UUID()
        let requestedGeneration = generation
        reconnectAttempt = 0
        await cancelInFlightWork()
        await attemptConnection(
            generation: requestedGeneration, isReconnect: true, activityStartedAt: activityStartedAt)
    }

    private func attemptConnection(
        generation requestedGeneration: UUID, isReconnect: Bool,
        activityStartedAt: ContinuousClock.Instant = .now
    ) async {
        guard generation == requestedGeneration, isForeground, !Task.isCancelled else { return }
        guard await waitForDriverTeardownWithinLimit() else {
            if generation == requestedGeneration, isForeground, !Task.isCancelled {
                if isReconnect { reconnectTask = nil }
                if isReconnect, targetAddressText != nil {
                    recoveryAfterDriverTeardown = (requestedGeneration, activityStartedAt)
                }
                transition(to: .failed(.timedOut(.disconnect)), activityStartedAt: activityStartedAt)
                if recoveryAfterDriverTeardown?.generation == requestedGeneration,
                    driverTeardownTask == nil
                {
                    recoveryAfterDriverTeardown = nil
                    scheduleReconnect(generation: requestedGeneration, activityStartedAt: activityStartedAt)
                }
            }
            return
        }
        guard connectionTask == nil,
            generation == requestedGeneration,
            isForeground,
            !Task.isCancelled,
            let targetAddressText
        else { return }

        let attemptNumber = max(1, reconnectAttempt)
        transition(
            to: isReconnect ? .reconnecting(attempt: attemptNumber) : .connecting,
            activityStartedAt: activityStartedAt)

        let id = UUID()
        connectionID = id
        let driver = driver
        let clock = clock
        let connectionTimeout = configuration.connectionTimeout
        let pairingTimeout = configuration.pairingTimeout
        let connectionTarget = connectionTarget
        let task = Task { [weak self] in
            try await RemoteSessionTimeout.runWithExtendableDeadline(
                operation: .connect,
                initialTimeout: connectionTimeout,
                clock: clock
            ) { extendDeadline in
                let onWaitingForApproval: @MainActor @Sendable () async -> Void = {
                    extendDeadline(pairingTimeout)
                    await self?.setPairingState(
                        generation: requestedGeneration,
                        connectionID: id,
                        activityStartedAt: activityStartedAt
                    )
                }
                if let connectionTarget {
                    return try await driver.connect(
                        to: connectionTarget,
                        onWaitingForApproval: onWaitingForApproval
                    )
                }
                return try await driver.connect(
                    addressText: targetAddressText,
                    onWaitingForApproval: onWaitingForApproval
                )
            }
        }
        connectionTask = task

        let result = await withTaskCancellationHandler {
            await task.result
        } onCancel: {
            task.cancel()
        }
        do {
            let tv = try result.get()
            guard generation == requestedGeneration, connectionID == id, isForeground else { return }
            try Task.checkCancellation()
            let liveness = await driver.peerLiveness()
            guard generation == requestedGeneration, connectionID == id, isForeground else { return }
            try Task.checkCancellation()
            connectionTask = nil
            connectionID = nil
            if isReconnect { reconnectTask = nil }
            // A successful first pairing turns a candidate into a remembered,
            // authenticated identity before any automatic reconnect can occur.
            self.connectionTarget = tv.connectionTarget
            if let liveness {
                guard
                    liveness.withOpenPeer({
                        peerLiveness = liveness
                        transition(to: .connected(tv), activityStartedAt: activityStartedAt)
                    })
                else {
                    recoverFromPeerLoss()
                    return
                }
            } else {
                transition(to: .connected(tv), activityStartedAt: activityStartedAt)
            }
            reconnectAttempt = 0
            consecutiveHealthFailures = 0
            startObservations(generation: requestedGeneration)
            if let liveness {
                monitorPeer(liveness, sessionGeneration: requestedGeneration)
            } else {
                startHealthChecks(generation: requestedGeneration)
            }
        } catch {
            guard generation == requestedGeneration, connectionID == id else { return }
            connectionTask = nil
            connectionID = nil
            if isReconnect { reconnectTask = nil }
            if Task.isCancelled || error is CancellationError {
                transition(to: .offline, activityStartedAt: activityStartedAt)
                beginDriverTeardownIfNeeded()
                return
            }
            handleConnectionFailure(
                error, generation: requestedGeneration, activityStartedAt: activityStartedAt)
        }
    }

    private func setPairingState(
        generation requestedGeneration: UUID, connectionID: UUID, activityStartedAt: ContinuousClock.Instant
    ) {
        guard generation == requestedGeneration, self.connectionID == connectionID, isForeground,
            !Task.isCancelled
        else { return }
        transition(to: .pairing, activityStartedAt: activityStartedAt)
    }

    private func handleConnectionFailure(
        _ error: Error, generation requestedGeneration: UUID,
        activityStartedAt: ContinuousClock.Instant
    ) {
        if let repair = error as? SamsungPairingRepairError {
            let identity = repair.identity.reportedDeviceID
            let confirmedDiscovery = connectionTarget?.expectedDiscoveredDeviceID == identity
            let retryTarget = TVConnectionTarget(
                brand: .samsung, reportedDeviceID: identity, address: repair.address, controlPort: 8002,
                suggestedDisplayName: confirmedDiscovery ? connectionTarget?.suggestedDisplayName : nil,
                discoveryIdentifier: confirmedDiscovery ? connectionTarget?.discoveryIdentifier : nil,
                expectedDiscoveredDeviceID: identity
            )
            transition(
                to: repair.reason == .savedPairingRejected ? .savedPairingRejected : .certificateChanged,
                activityStartedAt: activityStartedAt, samsungRepairTarget: retryTarget)
            return
        }
        if error as? SamsungPairingCoordinatorError == .pairingInProgress {
            // Cancellation can return before the previous attempt finishes credential cleanup.
            scheduleReconnect(generation: requestedGeneration, activityStartedAt: activityStartedAt)
            if reconnectTask == nil {
                transition(to: .failed(.timedOut(.connect)), activityStartedAt: activityStartedAt)
            }
            return
        }
        if let timeoutError = error as? RemoteSessionControllerError {
            transition(to: .failed(.timedOut(timeoutError.operation)), activityStartedAt: activityStartedAt)
            scheduleReconnect(generation: requestedGeneration, activityStartedAt: activityStartedAt)
            return
        }
        if error as? SamsungConnectionError == .pairingTimedOut {
            transition(to: .failed(.timedOut(.connect)), activityStartedAt: activityStartedAt)
            scheduleReconnect(generation: requestedGeneration, activityStartedAt: activityStartedAt)
            return
        }
        #if !HAFA_PUBLIC_BUILD
            if error as? SonyPairingCoordinatorError == .pairingTimedOut
                || error as? SonyPairingCoordinatorError == .remoteHandshakeTimedOut
            {
                transition(to: .failed(.timedOut(.connect)), activityStartedAt: activityStartedAt)
                scheduleReconnect(generation: requestedGeneration, activityStartedAt: activityStartedAt)
                return
            }
        #endif
        if error as? TVDriverError == .savedDeviceIdentityMismatch {
            transition(to: .failed(.savedDeviceIdentityMismatch), activityStartedAt: activityStartedAt)
            return
        }
        if error as? SamsungConnectionError == .denied {
            transition(to: .denied, activityStartedAt: activityStartedAt)
            return
        }
        if error as? SamsungPairingCoordinatorError == .savedPairingRejected {
            transition(to: .savedPairingRejected, activityStartedAt: activityStartedAt)
            return
        }
        if error as? SamsungPairingCoordinatorError == .certificateChanged {
            transition(to: .certificateChanged, activityStartedAt: activityStartedAt)
            return
        }
        #if !HAFA_PUBLIC_BUILD
            if error as? SonyPairingCoordinatorError == .certificateChanged
                || error as? SonyTLSChannelError == .certificateChanged
            {
                transition(to: .certificateChanged, activityStartedAt: activityStartedAt)
                return
            }
        #endif
        #if !HAFA_PUBLIC_BUILD
            if error as? SonyPairingCoordinatorError == .pairingRejected,
                connectionTarget?.brand == .sony,
                connectionTarget?.expectedSavedDeviceID != nil
            {
                // A rejected saved credential requires deliberate record-scoped repair.
                // Keep its expected identity out of the fresh-pairing manual fallback.
                transition(to: .savedPairingRejected, activityStartedAt: activityStartedAt)
                return
            }
        #endif
        #if !HAFA_PUBLIC_BUILD
            if error as? SonyPairingCoordinatorError == .invalidPairingCode
                || error as? SonyPairingCoordinatorError == .pairingRejected
                || error as? VizioPairingCoordinatorError == .pinRejected
            {
                transition(to: .denied, activityStartedAt: activityStartedAt)
                return
            }
        #endif
        #if !HAFA_PUBLIC_BUILD
            if error as? VizioPairingCoordinatorError == .savedPairingRejected {
                transition(to: .savedPairingRejected, activityStartedAt: activityStartedAt)
                return
            }
        #endif
        #if !HAFA_PUBLIC_BUILD
            if error as? VizioPairingCoordinatorError == .unrecognizedDeviceInfo {
                transition(to: .failed(.unrecognizedDeviceInfo(.vizio)), activityStartedAt: activityStartedAt)
                return
            }
        #endif
        #if !HAFA_PUBLIC_BUILD
            if error as? VizioPairingCoordinatorError == .certificateChanged
                || error as? VizioPairingCoordinatorError == .deviceIdentityChanged
                || error as? VizioHTTPSClientError == .certificateChanged
            {
                transition(to: .certificateChanged, activityStartedAt: activityStartedAt)
                return
            }
        #endif
        // Samsung's device-information probe is the first contact on every connect.
        // An unreadable reply from a remembered TV's cached address usually means
        // the TV is booting or the address moved, so keep saved-TV recovery alive.
        if error as? SamsungDeviceInfoError == .invalidResponse,
            connectionTarget?.expectedSavedDeviceID == nil
        {
            transition(to: .unsupported, activityStartedAt: activityStartedAt)
            return
        }
        if Self.isUnsupportedError(error) {
            transition(to: .unsupported, activityStartedAt: activityStartedAt)
            return
        }
        if Self.isOfflineError(error) {
            transition(to: .offline, activityStartedAt: activityStartedAt)
            scheduleReconnect(generation: requestedGeneration, activityStartedAt: activityStartedAt)
            return
        }
        transition(to: .failed(.unexpected), activityStartedAt: activityStartedAt)
    }

    /// Scheduling is an outcome of the original failure, not a newly executed attempt.
    /// Keep that cause through pending status; the timer starts fresh activity when it fires.
    private func scheduleReconnect(
        generation requestedGeneration: UUID, activityStartedAt: ContinuousClock.Instant
    ) {
        guard let delay = reconnectDelay else { return }
        guard isForeground,
            reconnectTask == nil,
            lastNetworkReachability != false
        else { return }

        let clock = clock
        reconnectTask = Task { [weak self] in
            do {
                try await clock.sleep(for: delay)
                try Task.checkCancellation()
                await self?.runScheduledReconnect(generation: requestedGeneration)
            } catch {
                await self?.clearReconnectTask(generation: requestedGeneration)
            }
        }
        transition(
            to: .reconnecting(attempt: max(1, reconnectAttempt + 1)), activityStartedAt: activityStartedAt)
    }

    private var reconnectDelay: Duration? {
        if configuration.reconnectDelays.indices.contains(reconnectAttempt) {
            return configuration.reconnectDelays[reconnectAttempt]
        }
        if configuration.repeatsLastReconnectDelay {
            return configuration.reconnectDelays.last
        }
        return nil
    }

    /// Projects automatic recovery before a potentially slow transport teardown begins.
    private func transitionToPendingReconnectIfAvailable(
        generation requestedGeneration: UUID, activityStartedAt: ContinuousClock.Instant
    ) {
        guard generation == requestedGeneration,
            reconnectDelay != nil,
            isForeground,
            reconnectTask == nil,
            lastNetworkReachability != false
        else { return }
        transition(
            to: .reconnecting(attempt: max(1, reconnectAttempt + 1)), activityStartedAt: activityStartedAt)
    }

    private func runScheduledReconnect(generation requestedGeneration: UUID) async {
        guard generation == requestedGeneration, isForeground, !Task.isCancelled else { return }
        reconnectAttempt += 1
        await attemptConnection(generation: requestedGeneration, isReconnect: true)
    }

    private func clearReconnectTask(generation requestedGeneration: UUID) {
        guard generation == requestedGeneration else { return }
        reconnectTask = nil
    }

    private func cancelInFlightWork() async {
        let drain = cancelSessionWork()
        await drain()
    }

    /// Invalidates ownership before returning a drain for the cancelled work.
    private func cancelSessionWork(exceptWrite: RemoteSessionWriteQueue.Entry? = nil)
        -> @Sendable () async -> Void
    {
        writeQueue.setScope(nil, cancellingActive: true, except: exceptWrite)
        stopPeerMonitoring()
        observationTask?.cancel()
        observationTask = nil
        let healthScheduleTask = healthScheduleTask
        self.healthScheduleTask = nil
        healthScheduleTask?.cancel()

        let healthProbeTask = healthProbeTask
        self.healthProbeTask = nil
        healthProbeID = nil
        healthProbeTask?.cancel()

        let networkLossTask = networkLossTask
        self.networkLossTask = nil
        networkLossTask?.cancel()

        reconnectTask?.cancel()
        reconnectTask = nil

        let connectionTask = connectionTask
        self.connectionTask = nil
        connectionID = nil
        connectionTask?.cancel()

        cancelConvenienceTasks()

        let commandTasks = Array(commandTasks.values)
        self.commandTasks.removeAll()
        for task in commandTasks {
            task.cancel()
        }

        return {
            _ = await connectionTask?.result
            _ = await healthScheduleTask?.result
            _ = await healthProbeTask?.result
            _ = await networkLossTask?.result
            for task in commandTasks {
                _ = await task.result
            }
        }
    }

    private func cancelConvenienceTasks() {
        for task in convenienceTasks.values { task.cancel() }
        convenienceTasks.removeAll()
    }

    private func startHealthChecks(generation requestedGeneration: UUID) {
        scheduleHealthCheck(
            generation: requestedGeneration,
            after: configuration.healthCheckInterval
        )
    }

    private func monitorPeer(_ liveness: TVPeerLiveness, sessionGeneration: UUID) {
        let socketGeneration = liveness.generation
        peerCloseTask = Task { [weak self] in
            for await _ in liveness.closeEvents {
                guard !Task.isCancelled, let self else { return }
                await self.confirmPeerLoss(
                    socketGeneration: socketGeneration, sessionGeneration: sessionGeneration)
            }
        }
        guard let interval = configuration.healthCheckInterval else { return }
        let clock = clock
        peerProbeTask = Task { [weak self] in
            var lastResponse = liveness.lastPeerResponse
            var delay = interval
            while !Task.isCancelled, !liveness.isClosed {
                do { try await clock.sleep(for: delay) } catch { return }
                guard !Task.isCancelled, !liveness.isClosed, self != nil else { return }

                let latestResponse = liveness.lastPeerResponse
                if latestResponse.sequence != lastResponse.sequence {
                    lastResponse = latestResponse
                    delay = interval - liveness.elapsed(since: latestResponse)
                    if delay > .zero { continue }
                }

                do {
                    try await RemoteSessionTimeout.run(
                        operation: .healthCheck, timeout: Self.peerProbeTimeout, clock: clock
                    ) { try await liveness.checkConnection() }
                } catch {
                    // A released controller no longer owns the socket it was probing.
                    guard !Task.isCancelled, self != nil else { return }
                    if liveness.expire(ifResponseSequence: latestResponse.sequence) { return }
                }
                lastResponse = liveness.lastPeerResponse
                delay = interval
            }
        }
        let driver = driver
        observationPollTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await clock.sleep(for: interval) } catch { return }
                guard let refresh = await self?.beginObservationRefresh(generation: sessionGeneration) else {
                    return
                }
                let observation = await Self.readObservation(driver: driver, clock: clock, refresh: refresh)
                await self?.finishObservationRefresh(observation, refresh: refresh)
            }
        }
    }

    private func confirmPeerLoss(socketGeneration: UUID, sessionGeneration: UUID) {
        guard generation == sessionGeneration, peerLiveness?.generation == socketGeneration, isForeground,
            case .connected = state
        else {
            return
        }
        if powerOffWriteGeneration == sessionGeneration {
            cancelPeerMonitoringTasks()
            return
        }
        recoverFromPeerLoss()
    }

    private func recoverFromPeerLoss() {
        let activityStartedAt = ContinuousClock.now
        let reconnectGeneration = UUID()
        generation = reconnectGeneration
        let drain = cancelSessionWork()
        transition(to: .offline, activityStartedAt: activityStartedAt)
        beginDriverTeardownIfNeeded(after: drain)
        scheduleReconnect(generation: reconnectGeneration, activityStartedAt: activityStartedAt)
    }

    private func stopPeerMonitoring() {
        peerLiveness = nil
        cancelPeerMonitoringTasks()
    }

    private func cancelPeerMonitoringTasks() {
        peerCloseTask?.cancel()
        peerCloseTask = nil
        peerProbeTask?.cancel()
        peerProbeTask = nil
        observationPollTask?.cancel()
        observationPollTask = nil
        observationRefreshID = nil
    }

    private func scheduleHealthCheck(
        generation requestedGeneration: UUID,
        after delay: Duration?
    ) {
        healthScheduleTask?.cancel()
        healthScheduleTask = nil
        guard let delay,
            generation == requestedGeneration,
            isForeground,
            case .connected = state,
            commandTasks.isEmpty, !writeQueue.hasWork
        else {
            return
        }
        let clock = clock
        healthScheduleTask = Task { [weak self] in
            do {
                try await clock.sleep(for: delay)
                try Task.checkCancellation()
                await self?.beginHealthCheck(generation: requestedGeneration)
            } catch {
                return
            }
        }
    }

    private func startObservations(generation requestedGeneration: UUID) {
        observationTask?.cancel()
        let driver = driver
        observationTask = Task { [weak self] in
            let observations = await driver.observations()
            for await observation in observations {
                guard !Task.isCancelled else { return }
                await self?.applyObservation(observation, generation: requestedGeneration)
            }
        }
    }

    private func applyObservation(_ observation: TVSessionObservation, generation requestedGeneration: UUID) {
        guard generation == requestedGeneration, isForeground,
            peerLiveness?.isClosed != true,
            case .connected(let television) = state,
            television.stableDeviceKey == observation.stableDeviceKey
        else { return }
        let updated = television.applying(observation)
        if updated != television { transition(to: .connected(updated)) }
    }

    private func beginHealthCheck(generation requestedGeneration: UUID) async {
        let activityStartedAt = ContinuousClock.now
        guard generation == requestedGeneration, isForeground, case .connected = state else {
            return
        }
        healthScheduleTask = nil
        guard commandTasks.isEmpty, !writeQueue.hasWork else { return }

        let probeID = UUID()
        let driver = driver
        let clock = clock
        let task = Task {
            try await RemoteSessionTimeout.run(
                operation: .healthCheck,
                timeout: configuration.healthCheckTimeout,
                clock: clock
            ) {
                try await driver.checkConnection()
                return try await driver.sessionObservation()
            }
        }
        healthProbeID = probeID
        healthProbeTask = task
        let result = await withTaskCancellationHandler {
            await task.result
        } onCancel: {
            task.cancel()
        }
        guard generation == requestedGeneration,
            healthProbeID == probeID,
            isForeground,
            case .connected = state
        else { return }
        healthProbeID = nil
        healthProbeTask = nil

        switch result {
        case .success(let observation):
            consecutiveHealthFailures = 0
            if let observation { applyObservation(observation, generation: requestedGeneration) }
            startHealthChecks(generation: requestedGeneration)
        case .failure(let error):
            if Task.isCancelled || error is CancellationError {
                return
            }
            if Self.isDefinitiveOfflineError(error) {
                Self.logger.notice("Health check confirmed a closed transport")
                await confirmConnectionLoss(
                    generation: requestedGeneration, activityStartedAt: activityStartedAt)
                return
            }
            consecutiveHealthFailures += 1
            if consecutiveHealthFailures < max(1, configuration.healthFailureThreshold) {
                Self.logger.info(
                    "Health check was inconclusive; keeping the session connected pending confirmation"
                )
                scheduleHealthCheck(
                    generation: requestedGeneration,
                    after: configuration.healthCheckRetryDelay
                )
                return
            }
            Self.logger.notice("Repeated health failures confirmed connection loss")
            await confirmConnectionLoss(generation: requestedGeneration, activityStartedAt: activityStartedAt)
        }
    }

    private func confirmConnectionLoss(
        generation requestedGeneration: UUID, activityStartedAt: ContinuousClock.Instant
    ) async {
        guard generation == requestedGeneration, isForeground else { return }
        consecutiveHealthFailures = 0
        healthScheduleTask?.cancel()
        healthScheduleTask = nil
        if healthProbeTask != nil {
            healthProbeTask?.cancel()
            healthProbeTask = nil
            healthProbeID = nil
        }
        transition(to: .offline, activityStartedAt: activityStartedAt)
        transitionToPendingReconnectIfAvailable(
            generation: requestedGeneration, activityStartedAt: activityStartedAt)
        await disconnectDriverWithinLimit()
        guard generation == requestedGeneration, isForeground else { return }
        scheduleReconnect(generation: requestedGeneration, activityStartedAt: activityStartedAt)
    }

    private func pauseHealthChecksForCommand() async {
        let healthScheduleTask = healthScheduleTask
        self.healthScheduleTask = nil
        healthScheduleTask?.cancel()

        let healthProbeTask = healthProbeTask
        self.healthProbeTask = nil
        healthProbeID = nil
        healthProbeTask?.cancel()

        _ = await healthScheduleTask?.result
        _ = await healthProbeTask?.result
    }

    private func scheduleNetworkLossConfirmation(
        generation requestedGeneration: UUID, activityStartedAt: ContinuousClock.Instant
    ) {
        networkLossTask?.cancel()
        let clock = clock
        let delay = configuration.networkLossGracePeriod
        networkLossTask = Task { [weak self] in
            do {
                try await clock.sleep(for: delay)
                try Task.checkCancellation()
                await self?.confirmNetworkLoss(
                    generation: requestedGeneration, activityStartedAt: activityStartedAt)
            } catch {
                return
            }
        }
    }

    private func confirmNetworkLoss(
        generation requestedGeneration: UUID, activityStartedAt: ContinuousClock.Instant
    ) async {
        guard generation == requestedGeneration,
            lastNetworkReachability == false,
            isForeground,
            targetAddressText != nil,
            !Task.isCancelled
        else { return }
        networkLossTask = nil
        Self.logger.notice("Sustained Wi-Fi path loss confirmed connection loss")
        generation = UUID()
        let teardownGeneration = generation
        await cancelInFlightWork()
        guard generation == teardownGeneration else { return }
        transition(to: .offline, activityStartedAt: activityStartedAt)
        await disconnectDriverWithinLimit()
    }

    private static func isDefinitiveOfflineError(_ error: Error) -> Bool {
        if let error = error as? SamsungConnectionError {
            return error == .notConnected
        }
        #if !HAFA_PUBLIC_BUILD
            if let error = error as? SonyTLSChannelError {
                return error == .connectionClosed
            }
        #endif
        #if !HAFA_PUBLIC_BUILD
            if let error = error as? VizioHTTPSClientError {
                return error == .notConnected
            }
        #endif
        if let error = error as? TVSessionDriverError {
            return error == .notConnected
        }
        return false
    }

    @discardableResult
    private func disconnectDriverWithinLimit() async -> Bool {
        beginDriverTeardownIfNeeded()
        return await waitForDriverTeardownWithinLimit()
    }

    /// Starts transport teardown without making a queued foreground event wait for it.
    private func beginDriverTeardownIfNeeded(after drain: (@Sendable () async -> Void)? = nil) {
        stopPeerMonitoring()
        observationTask?.cancel()
        observationTask = nil
        let previousTeardown = driverTeardownTask
        guard previousTeardown == nil || drain != nil else { return }

        let driver = driver
        let teardownID = UUID()
        let task = Task {
            // A superseding lifecycle edge can contribute work even while a close is pending.
            await previousTeardown?.value
            await drain?()
            await driver.disconnect()
        }
        driverTeardownID = teardownID
        driverTeardownTask = task
        Task { [weak self] in
            await task.value
            await self?.finishDriverTeardown(id: teardownID)
        }
    }

    private func waitForDriverTeardownWithinLimit() async -> Bool {
        let requestedGeneration = generation
        let clock = clock
        let timeout = configuration.disconnectTimeout
        while let task = driverTeardownTask, let id = driverTeardownID {
            do {
                try await RemoteSessionTimeout.run(
                    operation: .disconnect,
                    timeout: timeout,
                    clock: clock
                ) {
                    await task.value
                }
                finishDriverTeardown(id: id)
            } catch is CancellationError {
                // A superseded waiter does not own the shared teardown.
                return false
            } catch {
                if generation == requestedGeneration, driverTeardownID == id, !Task.isCancelled {
                    task.cancel()
                }
                return false
            }
        }
        return true
    }

    private func finishDriverTeardown(id: UUID) {
        guard driverTeardownID == id else { return }
        driverTeardownID = nil
        driverTeardownTask = nil
        let recovery = recoveryAfterDriverTeardown
        recoveryAfterDriverTeardown = nil
        guard let recovery, recovery.generation == generation,
            isForeground,
            targetAddressText != nil
        else { return }
        scheduleReconnect(generation: generation, activityStartedAt: recovery.activityStartedAt)
    }

    private func transition(
        to newState: RemoteSessionState, activityStartedAt: ContinuousClock.Instant = .now,
        samsungRepairTarget: TVConnectionTarget? = nil
    ) {
        let didChangeState = state != newState
        guard
            didChangeState || publishedStateRequestID != stateRequestID
                || publishedStateGeneration != generation || publishedActivityStartedAt != activityStartedAt
                || failedSamsungPairingTarget != samsungRepairTarget
        else { return }
        if case .connected = state {
            switch newState {
            case .connected:
                break
            default:
                stopPeerMonitoring()
                observationTask?.cancel()
                observationTask = nil
            }
        }
        if case .connected(let tv) = newState {
            if writeScope?.generation != generation || writeScope?.deviceKey != tv.stableDeviceKey {
                writeQueue.setScope(.init(generation: generation, deviceKey: tv.stableDeviceKey))
            }
        } else {
            writeQueue.setScope(nil)
        }
        if newState == .failed(.unexpected) { cancelConvenienceTasks() }
        state = newState
        failedSamsungPairingTarget = samsungRepairTarget
        publishedStateRequestID = stateRequestID
        publishedStateGeneration = generation
        publishedStateProducedAt = .now
        publishedActivityStartedAt = activityStartedAt
        if didChangeState {
            for continuation in stateContinuations.values { continuation.yield(newState) }
        }
        let update = currentStateUpdate()
        for continuation in stateUpdateContinuations.values { continuation.yield(update) }
    }

    private func removeStateContinuation(_ id: UUID) {
        stateContinuations[id] = nil
    }

    private static func isUnsupportedError(_ error: Error) -> Bool {
        if error as? SamsungPairingCoordinatorError == .unsupportedTokenAuthentication
            || error as? TVSessionDriverError == .unsupportedBrand
        {
            return true
        }
        #if !HAFA_PUBLIC_BUILD
            return error as? SonyPairingCoordinatorError == .unsupportedDevice
                || error as? VizioPairingCoordinatorError == .invalidTarget
        #else
            return false
        #endif
    }

    private static func isOfflineError(_ error: Error) -> Bool {
        if let error = error as? SamsungConnectionError {
            return error == .unavailable || error == .notConnected
        }
        if let error = error as? SamsungDeviceInfoError {
            return error == .unavailable || error == .invalidResponse
        }
        #if !HAFA_PUBLIC_BUILD
            if let error = error as? SonyTLSChannelError {
                return error == .unavailable || error == .connectionClosed
            }
        #endif
        #if !HAFA_PUBLIC_BUILD
            if let error = error as? VizioHTTPSClientError {
                return error == .unavailable || error == .notConnected
            }
        #endif
        if let error = error as? TVSessionDriverError {
            return error == .notConnected
        }
        return false
    }
}

enum RemoteSessionTimeout {
    static func run<Value: Sendable>(
        operation: RemoteSessionOperation,
        timeout: Duration,
        clock: any RemoteSessionClock,
        work: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        let race = RemoteSessionTimeoutRace<Value>()
        let workTask = Task {
            do {
                race.resolve(.success(try await work()))
            } catch {
                race.resolve(.failure(error))
            }
        }
        let timeoutTask = Task {
            do {
                try await clock.sleep(for: timeout)
                try Task.checkCancellation()
                race.resolve(.failure(RemoteSessionControllerError.timedOut(operation)))
            } catch is CancellationError {
                return
            } catch {
                race.resolve(.failure(error))
            }
        }

        defer {
            workTask.cancel()
            timeoutTask.cancel()
        }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                race.install(continuation)
            }
        } onCancel: {
            workTask.cancel()
            timeoutTask.cancel()
            race.resolve(.failure(CancellationError()))
        }
    }

    static func runWithExtendableDeadline<Value: Sendable>(
        operation: RemoteSessionOperation,
        initialTimeout: Duration,
        clock: any RemoteSessionClock,
        expireBeforeWriting: (@Sendable () -> Bool)? = nil,
        work:
            @escaping @Sendable (
                @escaping @Sendable (Duration) -> Void
            ) async throws -> Value
    ) async throws -> Value {
        let race = RemoteSessionTimeoutRace<Value>()
        let deadline = RemoteSessionResettableDeadline()
        let expire: @Sendable () -> Void = {
            race.resolve(.failure(RemoteSessionControllerError.timedOut(operation)))
        }
        let expireInitial: @Sendable () -> Void = {
            if let expireBeforeWriting {
                if expireBeforeWriting() { race.resolve(.failure(RemoteSessionPreWriteDrop())) }
            } else {
                expire()
            }
        }
        deadline.arm(timeout: initialTimeout, clock: clock, onExpire: expireInitial)

        let workTask = Task {
            do {
                let value = try await work { timeout in
                    deadline.arm(timeout: timeout, clock: clock, onExpire: expire)
                }
                race.resolve(.success(value))
            } catch {
                race.resolve(.failure(error))
            }
        }

        defer {
            workTask.cancel()
            deadline.cancel()
        }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                race.install(continuation)
            }
        } onCancel: {
            workTask.cancel()
            deadline.cancel()
            race.resolve(.failure(CancellationError()))
        }
    }
}

/// Owns one replaceable deadline without structurally awaiting cancellation-hostile work.
private final class RemoteSessionResettableDeadline: @unchecked Sendable {
    private let lock = NSLock()
    private var generation = 0
    private var task: Task<Void, Never>?

    deinit {
        cancel()
    }

    func arm(
        timeout: Duration,
        clock: any RemoteSessionClock,
        onExpire: @escaping @Sendable () -> Void
    ) {
        lock.lock()
        generation &+= 1
        let requestedGeneration = generation
        let previousTask = task
        task = Task { [weak self] in
            do {
                try await clock.sleep(for: timeout)
                try Task.checkCancellation()
                guard self?.claimExpiry(generation: requestedGeneration) == true else { return }
                onExpire()
            } catch {
                return
            }
        }
        lock.unlock()
        previousTask?.cancel()
    }

    func cancel() {
        lock.lock()
        generation &+= 1
        let task = task
        self.task = nil
        lock.unlock()
        task?.cancel()
    }

    private func claimExpiry(generation requestedGeneration: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard generation == requestedGeneration else { return false }
        task = nil
        return true
    }
}

/// Resolves a timeout race once without structurally awaiting a task that ignores cancellation.
final class RemoteSessionTimeoutRace<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Error>?
    private var pendingResult: Result<Value, Error>?
    private var isResolved = false

    deinit {}

    func install(_ continuation: CheckedContinuation<Value, Error>) {
        lock.lock()
        if let pendingResult {
            self.pendingResult = nil
            lock.unlock()
            continuation.resume(with: pendingResult)
        } else {
            self.continuation = continuation
            lock.unlock()
        }
    }

    func resolve(_ result: Result<Value, Error>) {
        lock.lock()
        guard !isResolved else {
            lock.unlock()
            return
        }
        isResolved = true
        if let continuation {
            self.continuation = nil
            lock.unlock()
            continuation.resume(with: result)
        } else {
            pendingResult = result
            lock.unlock()
        }
    }
}

/// Preserves command submission order while allowing each caller to cancel independently.
private actor RemoteSessionCommandSerializer {
    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Bool, Never>
    }

    private var isExecuting = false
    private var waiters: [Waiter] = []

    func perform(_ operation: @Sendable () async throws -> Void) async throws {
        try await acquire()
        defer { release() }
        try Task.checkCancellation()
        try await operation()
    }

    private func acquire() async throws {
        try Task.checkCancellation()
        if !isExecuting {
            isExecuting = true
            return
        }

        let waiterID = UUID()
        let acquired = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: false)
                } else {
                    waiters.append(Waiter(id: waiterID, continuation: continuation))
                }
            }
        } onCancel: {
            Task {
                await self.cancelWaiter(waiterID)
            }
        }
        guard acquired else { throw CancellationError() }
    }

    private func release() {
        if waiters.isEmpty {
            isExecuting = false
        } else {
            waiters.removeFirst().continuation.resume(returning: true)
        }
    }

    private func cancelWaiter(_ waiterID: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == waiterID }) else { return }
        waiters.remove(at: index).continuation.resume(returning: false)
    }
}

/// Distinguishes cancelled FIFO waiters from writes that may have reached the transport.
final class RemoteSessionCommandExecution: @unchecked Sendable {
    private let lock = NSLock()
    private var began = false
    private var preWriteExpired = false
    private var invalidatesConnection = false

    func begin(invalidatesConnection: Bool) throws {
        try lock.withLock {
            guard !preWriteExpired else { throw RemoteSessionPreWriteDrop() }
            began = true
            self.invalidatesConnection = invalidatesConnection
        }
    }

    func expireBeforeWriting() -> Bool {
        lock.withLock {
            guard !began else { return false }
            preWriteExpired = true
            return true
        }
    }

    var hasBegun: Bool { lock.withLock { began } }
    var invalidatesConnectionOnCancel: Bool { lock.withLock { invalidatesConnection } }
}
