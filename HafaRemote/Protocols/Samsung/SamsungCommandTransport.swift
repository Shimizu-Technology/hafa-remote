import Foundation

struct SamsungConnectionAttemptID: Hashable, Sendable {
    private let rawValue = UUID()
}

protocol SamsungTransporting: TVDriver {
    func connect(
        to address: PrivateIPv4Address,
        using credential: SamsungPairingCredential?,
        attemptID: SamsungConnectionAttemptID
    ) async throws -> SamsungPairingCredential

    func disconnect(attemptID: SamsungConnectionAttemptID) async
}

/// Owns the single secure Samsung WebSocket and its serialized command stream.
actor SamsungCommandTransport: SamsungTransporting {
    private var session: URLSession?
    private var webSocket: URLSessionWebSocketTask?
    private var attempts = SamsungConnectionAttemptTracker()
    private let commandSerializer = SamsungCommandSerializer()
    private var appQuery = SamsungAppListQuery()
    private var appReadTask: Task<Void, Never>?
    private var socketWriteResult: RemoteSessionTimeoutRace<Void>?
    private var liveness: TVPeerLiveness?
    private let pairingTimeout: Duration
    private let sendFrame:
        @Sendable (URLSessionWebSocketTask, URLSessionWebSocketTask.Message) async throws -> Void

    init(
        pairingTimeout: Duration = .seconds(45),
        sendFrame:
            @escaping @Sendable (URLSessionWebSocketTask, URLSessionWebSocketTask.Message) async throws ->
            Void = { try await $0.send($1) }
    ) {
        self.pairingTimeout = pairingTimeout
        self.sendFrame = sendFrame
    }

    func connect(
        to address: PrivateIPv4Address,
        using credential: SamsungPairingCredential?,
        attemptID: SamsungConnectionAttemptID
    ) async throws -> SamsungPairingCredential {
        try Task.checkCancellation()
        disconnectCurrentSocket()
        attempts.begin(attemptID)

        var attemptSession: URLSession?
        var attemptSocket: URLSessionWebSocketTask?
        var attemptDelegate: SamsungTrustDelegate?

        do {
            let trustMode: SamsungTrustMode
            if let credential {
                trustMode = .reconnect(expectedFingerprint: credential.certificateSHA256)
            } else {
                trustMode = .firstPairingRequiringOnTVApproval
            }
            let liveness = TVPeerLiveness { [weak self] generation in
                guard let self else { throw SamsungConnectionError.notConnected }
                try await self.checkConnection(generation: generation)
            }
            let delegate = SamsungTrustDelegate(
                address: address, mode: trustMode, onWebSocketClosed: liveness.close)
            attemptDelegate = delegate
            let configuration = URLSessionConfiguration.ephemeral
            configuration.waitsForConnectivity = false
            let endpoint = try SamsungWebSocketURLBuilder.url(
                address: address,
                token: credential?.token
            )

            // The explicit pairing timeout below must not shorten the lifetime
            // of the established remote-control socket.
            try Task.checkCancellation()
            let createdSession = URLSession(
                configuration: configuration,
                delegate: delegate,
                delegateQueue: nil
            )
            let createdSocket = createdSession.webSocketTask(with: endpoint)
            attemptSession = createdSession
            attemptSocket = createdSocket
            installSocket(createdSocket, in: createdSession, liveness: liveness)
            createdSocket.maximumMessageSize = 1_048_576
            createdSocket.resume()

            let token = try await waitForPairingToken(
                on: createdSocket,
                trustMode: trustMode,
                existingCredential: credential
            )
            try Task.checkCancellation()
            guard attempts.isCurrent(attemptID), !liveness.isClosed else {
                throw SamsungConnectionError.unavailable
            }
            guard let fingerprint = delegate.candidateFingerprint else {
                throw SamsungConnectionError.missingCertificate
            }
            liveness.recordResponse()
            let query = appQuery
            appReadTask = Task {
                await Self.readEvents(liveness: liveness, query: query) {
                    try await createdSocket.receive()
                }
                if liveness.isClosed { createdSocket.cancel(with: .goingAway, reason: nil) }
            }
            return try SamsungPairingCredential(
                token: token,
                certificateSHA256: fingerprint
            )
        } catch {
            let trustFailure = attemptDelegate?.failure
            if attempts.finishIfCurrent(attemptID) {
                disconnectCurrentSocket()
            } else {
                // This suspended attempt was replaced. Close only its captured
                // resources so it cannot tear down the newer active socket.
                attemptSocket?.cancel(with: .goingAway, reason: nil)
                attemptSession?.invalidateAndCancel()
            }
            if Task.isCancelled || error is CancellationError {
                throw CancellationError()
            }
            if trustFailure == .certificateChanged {
                throw SamsungConnectionError.certificateChanged
            }
            if trustFailure == .missingCertificate || trustFailure == .unexpectedEndpoint {
                throw SamsungConnectionError.missingCertificate
            }
            if let connectionError = error as? SamsungConnectionError {
                throw connectionError
            }
            throw SamsungConnectionError.unavailable
        }
    }

    func installSocket(
        _ socket: URLSessionWebSocketTask, in session: URLSession, liveness: TVPeerLiveness,
        appQuery: SamsungAppListQuery = SamsungAppListQuery()
    ) {
        self.session = session
        webSocket = socket
        self.liveness = liveness
        self.appQuery = appQuery
    }

    func convenience(_ request: TVConvenienceRequest) async throws -> TVConvenienceResponse {
        try await convenience(request) { _, write in try await write() }
    }

    func convenience(_ request: TVConvenienceRequest, scheduleWrite: @escaping TVConvenienceWriteScheduler)
        async throws -> TVConvenienceResponse
    {
        guard let socket = webSocket, let liveness, !liveness.isClosed else {
            throw SamsungConnectionError.notConnected
        }
        let query = appQuery
        let requestCatalog: SamsungAppListQuery.Send = { [self] beginWrite in
            let message = try SamsungAppCodec.request()
            _ = try await scheduleWrite(.catalogFrame) {
                try await self.writeFrames(
                    [message], on: socket, peer: liveness, beginCatalogWrite: beginWrite)
                return .sent
            }
        }
        switch request {
        case .apps:
            let apps = try await query.query(send: requestCatalog)
            try Task.checkCancellation()
            guard webSocket === socket, !liveness.isClosed else { throw CancellationError() }
            return .apps(apps)
        case .launch(let app):
            guard app.target.brand == .samsung else { throw TVConvenienceError.wrongTV }
            let available = try await query.catalogForLaunch(send: requestCatalog)
            try Task.checkCancellation()
            guard webSocket === socket, !liveness.isClosed else { throw CancellationError() }
            guard available.contains(where: { $0.target == app.target }) else {
                throw TVConvenienceError.unavailable
            }
            let message = try SamsungAppCodec.launch(app)
            return try await scheduleWrite(.mutation) { [self] in
                try await writeAppFrame(message, on: socket, peer: liveness)
            }
        default: throw TVConvenienceError.unavailable
        }
    }

    private func writeAppFrame(
        _ message: URLSessionWebSocketTask.Message, on socket: URLSessionWebSocketTask, peer: TVPeerLiveness
    ) async throws -> TVConvenienceResponse {
        try await writeFrames([message], on: socket, peer: peer)
        return .sent
    }

    private func writeFrames(
        _ messages: [URLSessionWebSocketTask.Message], on socket: URLSessionWebSocketTask,
        peer: TVPeerLiveness, beginCatalogWrite: SamsungAppListQuery.StartWrite? = nil
    ) async throws {
        try await commandSerializer.perform { [self] in
            try await sendFrames(messages, on: socket, peer: peer, beginCatalogWrite: beginCatalogWrite)
        }
    }

    private func sendFrames(
        _ messages: [URLSessionWebSocketTask.Message], on socket: URLSessionWebSocketTask,
        peer: TVPeerLiveness, beginCatalogWrite: SamsungAppListQuery.StartWrite?
    ) async throws {
        guard webSocket === socket, liveness === peer, !peer.isClosed else { throw CancellationError() }
        try RemoteCommandWriteContext.check()
        try beginCatalogWrite?()

        let result = RemoteSessionTimeoutRace<Void>()
        socketWriteResult = result
        let sending = Task { [sendFrame] in
            do {
                try await Self.performSocketWrite {
                    for message in messages {
                        try Task.checkCancellation()
                        try await sendFrame(socket, message)
                    }
                }
                result.resolve(.success(()))
            } catch {
                result.resolve(.failure(error))
            }
        }
        defer {
            sending.cancel()
            if socketWriteResult === result { socketWriteResult = nil }
        }
        // The session cancels this wait at the write deadline even if a socket callback never arrives.
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { result.install($0) }
        } onCancel: {
            sending.cancel()
            result.resolve(.failure(CancellationError()))
        }
    }

    /// Preserves cancellation and the typed recovery path for socket writes.
    static func performSocketWrite(_ operation: @escaping @Sendable () async throws -> Void) async throws {
        do {
            try Task.checkCancellation()
            try await operation()
            try Task.checkCancellation()
        } catch {
            if Task.isCancelled || error is CancellationError { throw CancellationError() }
            throw SamsungConnectionError.unavailable
        }
    }

    static func readEvents(
        liveness: TVPeerLiveness, query: SamsungAppListQuery,
        receive: @Sendable () async throws -> URLSessionWebSocketTask.Message
    ) async {
        do {
            while !liveness.isClosed, !Task.isCancelled {
                let message = try await receive()
                guard !liveness.isClosed, !Task.isCancelled else { return }
                if case .unauthorized = try? SamsungProtocolCodec.event(from: message) {
                    liveness.close()
                    await query.receive(.failure(SamsungConnectionError.denied))
                    return
                }
                liveness.recordResponse()
                do {
                    if let apps = try SamsungAppCodec.apps(from: message) {
                        await query.receive(.success(apps))
                    }
                } catch { await query.receive(.failure(TVConvenienceError.invalidResponse)) }
            }
        } catch {
            guard !Task.isCancelled else { return }
            liveness.close()
            await query.receive(.failure(SamsungConnectionError.unavailable))
        }
    }

    func send(_ command: RemoteCommand) async throws {
        guard let webSocket, let liveness, !liveness.isClosed else {
            throw SamsungConnectionError.notConnected
        }
        let message = try SamsungProtocolCodec.remoteMessage(for: command)
        try await writeFrames([message], on: webSocket, peer: liveness)
    }

    func sendText(_ input: RemoteTextInput) async throws {
        guard let webSocket, let liveness, !liveness.isClosed else {
            throw SamsungConnectionError.notConnected
        }
        let messages = try SamsungProtocolCodec.textMessages(for: input)
        try await writeFrames(messages, on: webSocket, peer: liveness)
    }

    func checkConnection() async throws {
        guard let liveness else { throw SamsungConnectionError.notConnected }
        try await liveness.checkConnection()
    }

    func checkConnection(generation: UUID) async throws {
        guard let webSocket, let liveness, liveness.generation == generation else {
            throw SamsungConnectionError.notConnected
        }
        let isTerminallyClosed: @Sendable () -> Bool = {
            liveness.isClosed
                || webSocket.state == .completed
                || webSocket.state == .canceling
        }
        try Task.checkCancellation()
        do {
            guard !isTerminallyClosed() else { throw SamsungConnectionError.notConnected }
            try await Self.runHealthProbe(isTerminallyClosed: isTerminallyClosed) {
                try await SamsungPingProbe.run(on: webSocket)
            }
            guard self.webSocket === webSocket else { throw CancellationError() }
            guard !isTerminallyClosed() else { throw SamsungConnectionError.notConnected }
        } catch SamsungConnectionError.notConnected {
            liveness.close()
            throw SamsungConnectionError.notConnected
        }
    }

    func peerLiveness() async -> TVPeerLiveness? { liveness }

    static func runHealthProbe(
        isTerminallyClosed: @escaping @Sendable () -> Bool = { false },
        _ operation: @escaping @Sendable () async throws -> Void
    ) async throws {
        do {
            try await operation()
            try Task.checkCancellation()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            if let error = error as? SamsungConnectionError {
                throw error
            }
            if isTerminallyClosed() {
                throw SamsungConnectionError.notConnected
            }
            throw SamsungConnectionError.unavailable
        }
    }

    func disconnect() async {
        disconnectCurrentSocket()
    }

    func disconnect(attemptID: SamsungConnectionAttemptID) async {
        guard attempts.isCurrent(attemptID) else { return }
        disconnectCurrentSocket()
    }

    private func waitForPairingToken(
        on webSocket: URLSessionWebSocketTask,
        trustMode: SamsungTrustMode,
        existingCredential: SamsungPairingCredential?
    ) async throws -> String {
        let timeout = pairingTimeout
        return try await withThrowingTaskGroup(of: String.self) { group in
            group.addTask {
                while true {
                    let message = try await webSocket.receive()
                    switch try SamsungProtocolCodec.event(from: message) {
                    case .connected(let receivedToken):
                        switch trustMode {
                        case .firstPairingRequiringOnTVApproval:
                            // The returned token proves the user completed Samsung's
                            // physical Allow prompt before the candidate pin is saved.
                            guard let receivedToken, !receivedToken.isEmpty else {
                                throw SamsungConnectionError.missingPairingToken
                            }
                            return receivedToken
                        case .reconnect:
                            guard let token = receivedToken ?? existingCredential?.token,
                                !token.isEmpty
                            else {
                                throw SamsungConnectionError.missingPairingToken
                            }
                            return token
                        }
                    case .unauthorized:
                        throw SamsungConnectionError.denied
                    case .ignored:
                        continue
                    }
                }
            }
            group.addTask {
                try await Task.sleep(for: timeout)
                webSocket.cancel(with: .goingAway, reason: nil)
                throw SamsungConnectionError.pairingTimedOut
            }

            guard let token = try await group.next() else {
                throw SamsungConnectionError.invalidResponse
            }
            group.cancelAll()
            return token
        }
    }

    private func disconnectCurrentSocket() {
        let oldQuery = appQuery
        appQuery = SamsungAppListQuery()
        Task { await oldQuery.receive(.failure(CancellationError())) }
        liveness?.close()
        liveness = nil
        appReadTask?.cancel()
        appReadTask = nil
        attempts.invalidate()
        webSocket?.cancel(with: .goingAway, reason: nil)
        session?.invalidateAndCancel()
        webSocket = nil
        session = nil
        let result = socketWriteResult
        socketWriteResult = nil
        result?.resolve(.failure(CancellationError()))
    }
}

/// Waits for one WebSocket pong without occupying the user-command FIFO.
enum SamsungPingProbe {
    static func run(on webSocket: URLSessionWebSocketTask) async throws {
        try await run { handler in
            webSocket.sendPing(pongReceiveHandler: handler)
        }
    }

    static func run(
        _ sendPing: (@escaping @Sendable (Error?) -> Void) -> Void
    ) async throws {
        try await run(beforeSending: {}, sendPing: sendPing)
    }

    static func run(
        beforeSending: @escaping @Sendable () -> Void,
        sendPing: (@escaping @Sendable (Error?) -> Void) -> Void
    ) async throws {
        let race = SamsungPingProbeRace()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard race.install(continuation) else { return }
                beforeSending()
                race.sendUnlessResolved(sendPing)
            }
        } onCancel: {
            race.resolve(.failure(CancellationError()))
        }
    }
}

/// Resolves cancellation and a late pong callback exactly once.
private final class SamsungPingProbeRace: @unchecked Sendable {
    // Recursive locking lets a synthetic or future send implementation invoke its
    // callback synchronously while cancellation and send remain one atomic decision.
    private let lock = NSRecursiveLock()
    private var continuation: CheckedContinuation<Void, Error>?
    private var result: Result<Void, Error>?

    func install(_ continuation: CheckedContinuation<Void, Error>) -> Bool {
        lock.lock()
        if let result {
            lock.unlock()
            continuation.resume(with: result)
            return false
        }
        self.continuation = continuation
        lock.unlock()
        return true
    }

    func sendUnlessResolved(
        _ sendPing: (@escaping @Sendable (Error?) -> Void) -> Void
    ) {
        lock.lock()
        guard result == nil else {
            lock.unlock()
            return
        }
        sendPing { error in
            if let error {
                self.resolve(.failure(error))
            } else {
                self.resolve(.success(()))
            }
        }
        lock.unlock()
    }

    func resolve(_ result: Result<Void, Error>) {
        lock.lock()
        guard self.result == nil else {
            lock.unlock()
            return
        }
        self.result = result
        let continuation = continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(with: result)
    }
}

/// Provides a FIFO, cancellation-aware boundary around WebSocket writes.
actor SamsungCommandSerializer {
    private var isExecuting = false
    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Bool, Never>
    }
    private var waiters: [Waiter] = []
    private let ownershipHandoffHook: @Sendable () async -> Void

    init(ownershipHandoffHook: @escaping @Sendable () async -> Void = {}) {
        self.ownershipHandoffHook = ownershipHandoffHook
    }

    func perform(_ operation: @Sendable () async throws -> Void) async throws {
        try await acquire()
        defer { release() }
        await ownershipHandoffHook()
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

/// Makes actor reentrancy explicit: cleanup from a suspended attempt can only
/// invalidate the generation that created it.
struct SamsungConnectionAttemptTracker: Sendable {
    private var activeID: SamsungConnectionAttemptID?

    mutating func begin(_ attemptID: SamsungConnectionAttemptID) {
        activeID = attemptID
    }

    func isCurrent(_ attemptID: SamsungConnectionAttemptID) -> Bool {
        activeID == attemptID
    }

    mutating func finishIfCurrent(_ attemptID: SamsungConnectionAttemptID) -> Bool {
        guard isCurrent(attemptID) else { return false }
        activeID = nil
        return true
    }

    mutating func invalidate() {
        activeID = nil
    }
}

enum SamsungConnectionError: LocalizedError, Equatable, Sendable {
    case invalidEndpoint
    case unavailable
    case pairingTimedOut
    case denied
    case invalidResponse
    case missingCertificate
    case certificateChanged
    case missingPairingToken
    case notConnected

    var errorDescription: String? {
        switch self {
        case .invalidEndpoint:
            "Hafa Remote could not create a secure connection for that address."
        case .unavailable:
            "The secure TV connection could not be completed. Check that the TV is on and on the same Wi-Fi network."
        case .pairingTimedOut:
            "TV approval took too long. Try again and choose Allow on the TV."
        case .denied:
            "The TV did not approve Hafa Remote. Try again and choose Allow on the TV."
        case .invalidResponse:
            "The TV returned an unexpected pairing response."
        case .missingCertificate:
            "Hafa Remote could not verify the TV's secure connection."
        case .certificateChanged:
            "The TV's security identity changed. Forget this TV before pairing it again."
        case .missingPairingToken:
            "The TV connected without providing a pairing token."
        case .notConnected:
            "Connect to the TV before sending a command."
        }
    }
}
