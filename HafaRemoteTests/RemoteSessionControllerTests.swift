import Foundation
import Testing

@testable import HafaRemote

@Suite(DeterministicTestScope())
struct RemoteSessionControllerTests {
    @Test("Cancelled manual deadlines cannot be mistaken for live retry timers")
    func cancelledDeadlineIsHiddenBeforeDeferredCleanup() async throws {
        let cleanup = ManualClockCleanupBarrier()
        let clock = ManualRemoteSessionClock(beforeCancellationCleanup: { await cleanup.wait() })
        let deadline = Task { try await clock.sleep(for: .seconds(1)) }
        trackTestTask(deadline)
        try await clock.changes.wait { await clock.pendingSleeps.contains(.seconds(1)) }

        deadline.cancel()
        #expect(await clock.pendingSleeps.isEmpty)
        #expect(!(await clock.resumeFirst(matching: .seconds(1))))

        await cleanup.release()
        await #expect(throws: CancellationError.self) { try await deadline.value }
    }

    @Test(
        "Sony saved pairing rejection requires record-scoped repair, while fresh rejection stays denied",
        arguments: [false, true])
    func sonyRejectionPreservesSavedContext(isSaved: Bool) async throws {
        let address = try PrivateIPv4Address(documentationAddressForTesting: "192.0.2.42")
        let target = TVConnectionTarget(
            brand: .sony, reportedDeviceID: "synthetic-sony-advertisement", address: address,
            controlPort: 6466,
            expectedSavedDeviceID: isSaved ? "synthetic-authenticated-sony" : nil,
            discoveryIdentifier: "synthetic-sony-advertisement"
        )
        let controller = makeTestSession(driver: RejectingSonyPairingContextFixture())
        await controller.connect(to: target)
        #expect(await controller.state == (isSaved ? .savedPairingRejected : .denied))
        await controller.disconnect()
    }

    @Test("Observed power updates preserve identity and reset across foreground sessions")
    func observationCannotCrossSessionOrIdentityBoundary() async throws {
        let television = ConnectedTV(
            reportedDeviceID: "synthetic-observed-tv",
            address: try PrivateIPv4Address(documentationAddressForTesting: "198.51.100.43"),
            modelName: "Synthetic Model", firmwareVersion: nil
        )
        let driver = ObservedPowerFixture(television: television)
        let session = makeTestSession(
            driver: driver, configuration: testConfiguration(reconnectDelays: []))
        await session.connect(to: television.connectionTarget)
        await driver.publish(power: .standby, identity: television.stableDeviceKey)
        try await waitForState(
            session,
            .connected(
                television.applying(
                    TVSessionObservation(stableDeviceKey: television.stableDeviceKey, powerState: .standby))))
        await driver.publish(power: .on, identity: "samsung:synthetic-other-tv")
        // The explicit refresh awaits consumption of the same foreign snapshot,
        // rather than relying on scheduler yields to drain the observation stream.
        await session.refreshObservation()
        #expect(
            await session.state
                == .connected(
                    television.applying(
                        TVSessionObservation(
                            stableDeviceKey: television.stableDeviceKey, powerState: .standby))))
        await session.applicationDidEnterBackground()
        await driver.publish(power: .on, identity: television.stableDeviceKey)
        #expect(await session.state == .offline)
        await session.applicationWillEnterForeground()
        try await waitForState(session, .connected(television))
        await session.disconnect()
    }

    @Test(
        "Local unsupported controls preserve the connected session",
        arguments: [TVDriverError.unsupportedCommand, .unsupportedTextInput])
    func unsupportedControlDoesNotFailTransport(rejection: TVDriverError) async throws {
        let television = ConnectedTV(
            reportedDeviceID: "synthetic-unsupported-control-tv",
            address: try PrivateIPv4Address(documentationAddressForTesting: "192.0.2.43"),
            modelName: "Synthetic Model", firmwareVersion: nil
        )
        let driver = ObservedPowerFixture(
            television: television, sendError: rejection == .unsupportedCommand ? rejection : nil)
        let session = makeTestSession(
            driver: driver, configuration: testConfiguration(reconnectDelays: []))
        await session.connect(to: television.connectionTarget)
        await #expect(throws: rejection) {
            if rejection == .unsupportedCommand {
                try await session.send(.select)
            } else {
                try await session.sendText(RemoteTextInput("synthetic input"))
            }
        }
        #expect(await session.state == .connected(television))
        try await session.send(.select)
        #expect(await session.state == .connected(television))
        await session.disconnect()
    }

    @MainActor
    @Test("The UI projection drops stale power when its transport disconnects")
    func storeResetsRememberedPower() async throws {
        let television = ConnectedTV(
            reportedDeviceID: "synthetic-observed-tv",
            address: try PrivateIPv4Address(documentationAddressForTesting: "198.51.100.44"),
            modelName: "Synthetic Model", firmwareVersion: nil
        )
        let driver = ObservedPowerFixture(television: television)
        let store = RemoteSessionStore(controller: makeTestSession(driver: driver))
        await store.connect(to: television.connectionTarget)
        await driver.publish(power: .on, identity: television.stableDeviceKey)
        try await waitForObservedState { store.observedPowerState == .on }
        await store.disconnect(clearRememberedTV: false)
        try await waitForObservedState { store.state == .idle }
        #expect(store.observedPowerState == .unknown)
        #expect(store.lastConnectedTV?.powerState == .unknown)
    }

    @Test("Production recovery stops after bounded automatic attempts and preserves manual retry")
    func boundedReconnectLeavesRecoveryAvailable() async throws {
        let clock = ManualRemoteSessionClock()
        let driver = MockRemoteSessionDriver(outcomes: Array(repeating: .failure(.offline), count: 7))
        let session = makeTestSession(driver: driver, clock: clock, configuration: .production)
        let target = TVConnectionTarget(
            brand: .samsung, reportedDeviceID: "synthetic-saved-tv",
            address: try PrivateIPv4Address(documentationAddressForTesting: "192.0.2.44"),
            controlPort: 8002, expectedSavedDeviceID: "synthetic-saved-tv"
        )
        await session.connect(to: target)
        for delay in RemoteSessionConfiguration.production.reconnectDelays {
            try await resume(clock: clock, duration: delay)
        }
        try await waitForState(session, .offline)
        #expect(await driver.connectCallCount == 6)
        #expect(await clock.pendingSleeps.isEmpty)
        await session.connect(to: target)
        #expect(await driver.connectCallCount == 7)
        await session.disconnect()
    }

    @Test(
        "An unreachable saved Samsung TV stays offline and keeps automatic recovery",
        arguments: [MockConnectionFailure.samsungDeviceInfoUnavailable, .samsungDeviceInfoInvalid])
    fileprivate func samsungDeviceInfoFailureKeepsSavedRecovery(failure: MockConnectionFailure) async throws {
        let clock = ManualRemoteSessionClock()
        let tv = try documentationTV(address: "192.0.2.45", reportedDeviceID: "synthetic-saved-tv")
        let driver = MockRemoteSessionDriver(
            outcomes: [.failure(failure), .success(tv: tv, announcesPairing: false)])
        let session = makeTestSession(driver: driver, clock: clock, configuration: .production)
        await session.connect(to: tv.connectionTarget)
        // Offline, not a dead-end failure: the bounded retry is already scheduled.
        #expect(await session.state == .reconnecting(attempt: 1))
        let firstDelay = try #require(RemoteSessionConfiguration.production.reconnectDelays.first)
        try await resume(clock: clock, duration: firstDelay)
        try await waitForState(session, .connected(tv))
        #expect(await driver.connectCallCount == 2)
        await session.disconnect()
    }

    @Test("A new address that does not answer as a supported TV is reported as unsupported")
    func unreadableNewAddressIsUnsupported() async throws {
        let driver = MockRemoteSessionDriver(outcomes: [.failure(.samsungDeviceInfoInvalid)])
        let session = makeTestSession(
            driver: driver, configuration: testConfiguration(reconnectDelays: [.seconds(1)]))
        await session.connect(to: "192.0.2.46")
        #expect(await session.state == .unsupported)
        #expect(await driver.connectCallCount == 1)
        await session.disconnect()
    }

    @Test("Turning the TV off from the app reconnects on the next foreground return")
    func powerOffReconnectsOnNextForeground() async throws {
        let tv = try documentationTV(address: "192.0.2.47", reportedDeviceID: "synthetic-power-tv")
        let driver = MockRemoteSessionDriver(
            outcomes: [.success(tv: tv, announcesPairing: false), .success(tv: tv, announcesPairing: false)])
        let session = makeTestSession(
            driver: driver, configuration: testConfiguration(reconnectDelays: []))
        await session.connect(to: tv.connectionTarget)
        #expect(await session.state == .connected(tv))

        #expect(try await session.powerOffAndDisconnect(expectedDeviceKey: tv.stableDeviceKey))
        #expect(await session.state == .idle)
        #expect(await driver.sentCommands == [.powerOff])
        await session.networkReachabilityChanged(isReachable: false)
        await session.networkReachabilityChanged(isReachable: true)
        #expect(await driver.connectCallCount == 1)

        await session.applicationDidEnterBackground()
        #expect(await session.state == .idle)
        await session.applicationWillEnterForeground()
        try await waitForState(session, .connected(tv))
        #expect(await driver.connectCallCount == 2)
        await session.disconnect()
    }

    @Test("An explicit disconnect after power-off forgets the pending foreground reconnect")
    func disconnectClearsPoweredOffTarget() async throws {
        let tv = try documentationTV(address: "192.0.2.48", reportedDeviceID: "synthetic-power-tv")
        let driver = MockRemoteSessionDriver(
            outcomes: [.success(tv: tv, announcesPairing: false), .success(tv: tv, announcesPairing: false)])
        let session = makeTestSession(
            driver: driver, configuration: testConfiguration(reconnectDelays: []))
        await session.connect(to: tv.connectionTarget)
        #expect(try await session.powerOffAndDisconnect(expectedDeviceKey: tv.stableDeviceKey))
        await session.disconnect()
        await session.applicationDidEnterBackground()
        await session.applicationWillEnterForeground()
        #expect(await session.state == .idle)
        #expect(await driver.connectCallCount == 1)
    }

    @Test("Automatic reconnect promotes first-pair discovery into a saved authenticated target")
    func reconnectPinsFirstPairedIdentity() async throws {
        let address = try PrivateIPv4Address(documentationAddressForTesting: "198.51.100.43")
        let tv = ConnectedTV(
            reportedDeviceID: "synthetic-authenticated-tv",
            address: address,
            modelName: "Synthetic Samsung",
            firmwareVersion: nil,
            discoveryIdentifier: "synthetic-advertisement"
        )
        let candidate = TVConnectionTarget(
            brand: .samsung,
            reportedDeviceID: "synthetic-advertisement",
            address: address,
            controlPort: 8002,
            discoveryIdentifier: "synthetic-advertisement"
        )
        let driver = MockRemoteSessionDriver(outcomes: [
            .success(tv: tv, announcesPairing: false),
            .success(tv: tv, announcesPairing: false),
        ])
        let session = makeTestSession(
            driver: driver, configuration: testConfiguration(reconnectDelays: []))
        await session.connect(to: candidate)
        await session.applicationDidEnterBackground()
        await session.applicationWillEnterForeground()
        try await waitForState(session, .connected(tv))

        #expect(await driver.presentedTargets == [candidate, tv.connectionTarget])
        #expect(await driver.presentedTargets.last?.expectedSavedDeviceID == tv.reportedDeviceID)
        await session.disconnect()
    }

    @Test("Production health policy tolerates one miss and the Vizio request deadline")
    func productionHealthPolicyIsResilient() {
        let configuration = RemoteSessionConfiguration.production

        #expect(configuration.healthFailureThreshold == 2)
        #expect(configuration.healthCheckTimeout == .seconds(16))
        #expect(configuration.healthCheckRetryDelay == .seconds(3))
        #expect(configuration.networkLossGracePeriod == .seconds(2))
    }

    @Test("Samsung reader EOF invalidates an already connected session")
    func samsungReaderEOFPublishesLoss() async throws {
        let tv = try documentationTV(address: "192.0.2.51", reportedDeviceID: "synthetic-eof-tv")
        let socket = SamsungPeerFixture()
        let driver = SamsungLivenessDriver(tv: tv, sockets: [socket])
        let session = makeTestSession(
            driver: driver, configuration: testConfiguration(reconnectDelays: []))
        await session.connect(to: tv.connectionTarget)
        #expect(await session.state == .connected(tv))

        await closeWithReaderEOF(socket)
        try await waitForState(session, .offline)
        #expect(socket.liveness.isClosed)
        await #expect(throws: RemoteSessionControllerError.notConnected) { try await session.send(.select) }
        await session.disconnect()
    }

    @Test(
        "EOF during every Samsung handoff uses the full bounded retry schedule without publishing connected")
    func samsungReaderEOFBeforePublicationUsesRetryBudget() async throws {
        let tv = try documentationTV(address: "192.0.2.55", reportedDeviceID: "synthetic-handoff-eof-tv")
        let sockets = (0..<3).map { _ in SamsungPeerFixture() }
        for socket in sockets { await closeWithReaderEOF(socket) }
        let clock = ManualRemoteSessionClock()
        let driver = SamsungLivenessDriver(tv: tv, sockets: sockets)
        let session = makeTestSession(
            driver: driver, clock: clock,
            configuration: testConfiguration(reconnectDelays: [.seconds(13), .seconds(17)]))
        var states = await session.states().makeAsyncIterator()
        #expect(await states.next() == .idle)

        await session.connect(to: tv.connectionTarget)
        #expect(await session.state == .reconnecting(attempt: 1))
        try await resume(clock: clock, duration: .seconds(13))
        try await waitForState(session, .reconnecting(attempt: 2))
        try await resume(clock: clock, duration: .seconds(17))
        try await waitForState(session, .offline)
        #expect(await driver.connectCallCount == 3)
        #expect(await clock.pendingSleeps.isEmpty)

        await session.disconnect()
        var published: [RemoteSessionState] = []
        while let state = await states.next(), state != .idle { published.append(state) }
        #expect(
            published == [
                .connecting, .offline, .reconnecting(attempt: 1), .offline, .reconnecting(attempt: 2),
                .offline,
            ])
    }

    @Test(
        "Samsung EOF after a power-off write waits for the result before deciding whether to retry",
        arguments: [true, false])
    func samsungPowerOffDuringReaderEOF(writeSucceeds: Bool) async throws {
        let tv = try documentationTV(address: "192.0.2.56", reportedDeviceID: "synthetic-power-eof-tv")
        let socket = SamsungPeerFixture()
        let replacement = SamsungPeerFixture()
        let clock = ManualRemoteSessionClock()
        let driver = SamsungLivenessDriver(
            tv: tv, sockets: [socket, replacement], suspendedCommand: .powerOff)
        let session = makeTestSession(
            driver: driver, clock: clock,
            configuration: testConfiguration(
                reconnectDelays: [.seconds(13)], healthCheckInterval: .seconds(5)))
        var updates = await session.stateUpdates().makeAsyncIterator()
        try #require(await updates.next() != nil)
        await session.connect(to: tv.connectionTarget)
        #expect(await updates.next()?.state == .connecting)
        let connected = try #require(await updates.next())
        #expect(connected.state == .connected(tv))
        #expect(await session.ownsStateUpdate(connected))
        try await clock.changes.wait { await clock.pendingSleeps.filter { $0 == .seconds(5) }.count == 2 }

        let powerOff = Task { try await session.powerOffAndDisconnect(expectedDeviceKey: tv.stableDeviceKey) }
        trackTestTask(powerOff)
        try await driver.changes.wait { await driver.hasSuspendedWrite }
        await closeWithReaderEOF(socket)
        // A cancelled quiet timer shows the controller handled EOF while the write was still parked.
        try await clock.changes.wait { await !clock.pendingSleeps.contains(.seconds(5)) }
        let ownership = await session.producerOwnership()
        #expect(ownership.snapshot.generation == connected.generation)
        #expect(!(await session.ownsStateUpdate(connected)))
        #expect(await !clock.pendingSleeps.contains(.seconds(13)))
        await driver.finishWrite(writeSucceeds ? .success(()) : .failure(SamsungConnectionError.unavailable))

        if writeSucceeds {
            #expect(try await powerOff.value)
            #expect(await session.state == .idle)
            await session.networkReachabilityChanged(isReachable: false)
            await session.networkReachabilityChanged(isReachable: true)
            #expect(await driver.connectCallCount == 1)
            #expect(await !clock.pendingSleeps.contains(.seconds(13)))
            await session.applicationDidEnterBackground()
            #expect(await session.state == .idle)
            await session.applicationWillEnterForeground()
        } else {
            await #expect(throws: SamsungConnectionError.unavailable) { _ = try await powerOff.value }
            #expect(await session.state == .reconnecting(attempt: 1))
            try await resume(clock: clock, duration: .seconds(13))
        }
        try await waitForState(session, .connected(tv))
        #expect(await driver.connectCallCount == 2)
        await session.disconnect()
    }

    @Test("An ordinary Samsung write recovers immediately even with power-off queued behind it")
    func samsungPeerLossDuringOrdinaryWriteRecoversImmediately() async throws {
        let tv = try documentationTV(address: "192.0.2.57", reportedDeviceID: "synthetic-command-eof-tv")
        let socket = SamsungPeerFixture()
        let clock = ManualRemoteSessionClock()
        let driver = SamsungLivenessDriver(tv: tv, sockets: [socket], suspendedCommand: .select)
        let writeEnqueued = TestStateSignal()
        let session = makeTestSession(
            driver: driver, clock: clock, configuration: testConfiguration(reconnectDelays: [.seconds(13)]),
            onWriteEnqueued: { writeEnqueued.notify() })
        await session.connect(to: tv.connectionTarget)
        let send = Task { try await session.send(.select) }
        trackTestTask(send)
        try await driver.changes.wait { await driver.hasSuspendedWrite }
        let powerOff = Task { try await session.powerOffAndDisconnect(expectedDeviceKey: tv.stableDeviceKey) }
        trackTestTask(powerOff)
        try await writeEnqueued.wait { session.waitingWriteCount == 1 }
        await closeWithReaderEOF(socket)
        try await clock.changes.wait { await clock.pendingSleeps.contains(.seconds(13)) }
        #expect(await session.state == .reconnecting(attempt: 1))
        #expect(await driver.hasSuspendedWrite)
        await driver.finishWrite(.success(()))
        _ = await send.result
        _ = await powerOff.result
        #expect(await driver.sentCommands == [.select])
        await session.disconnect()
    }

    @Test("An unexpected command failure stops Samsung monitoring and keeps its failure state on later EOF")
    func samsungUnexpectedSendFailureStopsMonitoring() async throws {
        let tv = try documentationTV(address: "192.0.2.58", reportedDeviceID: "synthetic-failed-write-tv")
        let socket = SamsungPeerFixture()
        let clock = ManualRemoteSessionClock()
        let driver = SamsungLivenessDriver(tv: tv, sockets: [socket], suspendedCommand: .select)
        let session = makeTestSession(
            driver: driver, clock: clock,
            configuration: testConfiguration(
                reconnectDelays: [.seconds(13)], healthCheckInterval: .seconds(5)))
        await session.connect(to: tv.connectionTarget)
        let connected = await session.producerOwnership().snapshot
        try await clock.changes.wait { await clock.pendingSleeps.filter { $0 == .seconds(5) }.count == 2 }
        let send = Task { try await session.send(.select) }
        trackTestTask(send)
        try await driver.changes.wait { await driver.hasSuspendedWrite }
        await driver.finishWrite(.failure(SamsungConnectionError.invalidResponse))
        await #expect(throws: SamsungConnectionError.invalidResponse) { try await send.value }
        #expect(await session.state == .failed(.unexpected))
        #expect(await !clock.pendingSleeps.contains(.seconds(5)))
        #expect(!(await session.ownsStateUpdate(connected)))

        await closeWithReaderEOF(socket)
        #expect(await session.state == .failed(.unexpected))
        #expect(await !clock.pendingSleeps.contains(.seconds(13)))
        await session.disconnect()
    }

    @Test("Samsung pairing cleanup schedules retry without an offline state", arguments: [false, true])
    func samsungPairingBusyRetries(fromForeground: Bool) async throws {
        let tv = try documentationTV(address: "192.0.2.59", reportedDeviceID: "synthetic-pairing-busy-tv")
        let clock = ManualRemoteSessionClock()
        let driver = MockRemoteSessionDriver(
            outcomes: (fromForeground ? [.success(tv: tv, announcesPairing: false)] : [])
                + [
                    .failure(.samsungPairingBusy), .failure(.samsungPairingBusy),
                    .success(tv: tv, announcesPairing: false),
                ])
        let session = makeTestSession(
            driver: driver, clock: clock,
            configuration: testConfiguration(reconnectDelays: [.seconds(13), .seconds(17)]))
        if fromForeground {
            await session.connect(to: tv.connectionTarget)
            await session.applicationDidEnterBackground()
        }
        var states = await session.states().makeAsyncIterator()
        try #require(await states.next() != nil)
        if fromForeground {
            await session.applicationWillEnterForeground()
        } else {
            await session.connect(to: tv.connectionTarget)
        }
        try await resume(clock: clock, duration: .seconds(13))
        try await resume(clock: clock, duration: .seconds(17))
        try await waitForState(session, .connected(tv))
        await session.disconnect()

        var published: [RemoteSessionState] = []
        while let state = await states.next(), state != .idle { published.append(state) }
        let progress: [RemoteSessionState] = [
            .reconnecting(attempt: 1), .reconnecting(attempt: 2), .connected(tv),
        ]
        #expect(published == (fromForeground ? progress : [.connecting] + progress))
    }

    @Test("A pairing that stays busy exhausts the retry budget and stops")
    func samsungPairingBusyExhaustsRetries() async throws {
        let tv = try documentationTV(address: "192.0.2.59", reportedDeviceID: "synthetic-pairing-busy-tv")
        let clock = ManualRemoteSessionClock()
        let driver = MockRemoteSessionDriver(
            outcomes: [
                .failure(.samsungPairingBusy), .failure(.samsungPairingBusy), .failure(.samsungPairingBusy),
            ])
        let session = makeTestSession(
            driver: driver, clock: clock,
            configuration: testConfiguration(reconnectDelays: [.seconds(13), .seconds(17)]))
        await session.connect(to: tv.connectionTarget)
        try await resume(clock: clock, duration: .seconds(13))
        try await resume(clock: clock, duration: .seconds(17))
        try await waitForState(session, .failed(.timedOut(.connect)))
        // No further retry is scheduled once the budget is spent.
        let pending = await clock.pendingSleeps
        #expect(!pending.contains(.seconds(13)) && !pending.contains(.seconds(17)))
        #expect(await session.state == .failed(.timedOut(.connect)))
        await session.disconnect()
    }

    @Test("Releasing the controller cancels an in-flight Samsung pong and observation")
    func samsungMonitoringEndsWithController() async throws {
        let tv = try documentationTV(address: "192.0.2.60", reportedDeviceID: "synthetic-monitor-owner-tv")
        let socket = SamsungPeerFixture()
        let clock = ManualRemoteSessionClock()
        let driver = SamsungLivenessDriver(tv: tv, sockets: [socket], stallsObservation: true)
        var session: RemoteSessionController? = RemoteSessionController(
            driver: driver, clock: clock,
            configuration: testConfiguration(reconnectDelays: [], healthCheckInterval: .seconds(5)))
        weak let owner = session
        DeterministicTestResources.onDisconnect { [weak session] in await session?.disconnect() }
        await session?.connect(to: tv.connectionTarget)
        try await advanceSamsungPolls(clock)
        try await socket.ping.waitForCallback()
        try await driver.changes.wait { await driver.observationCalls == 1 }
        try await clock.changes.wait { await clock.pendingSleeps.filter { $0 == .seconds(3) }.count == 2 }

        session = nil
        #expect(owner == nil)
        try await driver.changes.wait { await driver.expiredObservations == 1 }
        #expect(await clock.pendingSleeps.isEmpty)
        socket.ping.complete(error: nil)
        #expect(!socket.liveness.isClosed)
    }

    @Test("An authenticated Samsung frame extends the quiet interval and invalidates the old expiry")
    func samsungFrameExtendsQuietInterval() async throws {
        let tv = try documentationTV(address: "192.0.2.61", reportedDeviceID: "synthetic-active-frame-tv")
        let now = ManualInputTime()
        let socket = SamsungPeerFixture(now: now)
        let clock = ManualRemoteSessionClock()
        let interval = Duration.seconds(60)
        let driver = SamsungLivenessDriver(tv: tv, sockets: [socket])
        let session = makeTestSession(
            driver: driver, clock: clock,
            configuration: testConfiguration(reconnectDelays: [], healthCheckInterval: interval))
        await session.connect(to: tv.connectionTarget)
        try await clock.changes.wait { await clock.pendingSleeps.filter { $0 == interval }.count == 2 }
        let receiver = SyntheticSamsungFrameReceiver()
        let originalSequence = socket.liveness.lastPeerResponse.sequence
        let read = Task {
            await SamsungCommandTransport.readEvents(
                liveness: socket.liveness, query: SamsungAppListQuery()
            ) {
                try await receiver.receive()
            }
        }
        trackTestTask(read)
        try await receiver.changes.wait { await receiver.isWaitingForEOF }
        #expect(socket.liveness.lastPeerResponse.sequence == originalSequence + 1)
        #expect(!socket.liveness.expire(ifResponseSequence: originalSequence))
        now.advance(by: .seconds(1))
        try await resume(clock: clock, duration: interval)
        try await resume(clock: clock, duration: interval)
        let extendedDelay = interval - .seconds(1)
        try await clock.changes.wait { await clock.pendingSleeps.contains(extendedDelay) }
        #expect(!socket.ping.hasPendingCallback)
        try await resume(clock: clock, duration: extendedDelay)
        try await socket.ping.waitForCallback()
        await receiver.finish()
        await read.value
        try await waitForState(session, .offline)
        socket.ping.complete(error: nil)
        await session.disconnect()
    }

    private func closeWithReaderEOF(_ socket: SamsungPeerFixture) async {
        await SamsungCommandTransport.readEvents(liveness: socket.liveness, query: SamsungAppListQuery()) {
            throw URLError(.networkConnectionLost)
        }
    }

    @Test("A late Samsung pong cannot supply peer evidence for the replacement socket")
    func lateSamsungPongCannotKeepReplacementConnected() async throws {
        let tv = try documentationTV(address: "192.0.2.52", reportedDeviceID: "synthetic-pong-generation-tv")
        let old = SamsungPeerFixture()
        let current = SamsungPeerFixture()
        let clock = ManualRemoteSessionClock()
        let driver = SamsungLivenessDriver(tv: tv, sockets: [old, current])
        let session = makeTestSession(
            driver: driver, clock: clock,
            configuration: testConfiguration(reconnectDelays: [], healthCheckInterval: .seconds(5)))
        await session.connect(to: tv.connectionTarget)
        try await advanceSamsungPolls(clock)
        try await old.ping.waitForCallback()

        await session.connect(to: tv.connectionTarget)
        #expect(old.liveness.generation != current.liveness.generation)
        try await advanceSamsungPolls(clock)
        try await current.ping.waitForCallback()
        let currentResponse = current.liveness.lastPeerResponse
        let oldResponse = old.liveness.lastPeerResponse
        old.ping.complete(error: nil)
        #expect(current.liveness.lastPeerResponse.sequence == currentResponse.sequence)
        #expect(await session.state == .connected(tv))

        try await clock.changes.wait { await clock.pendingSleeps.contains(.seconds(5)) }
        try await resume(clock: clock, duration: .seconds(3))
        try await waitForState(session, .offline)
        #expect(old.liveness.lastPeerResponse.sequence == oldResponse.sequence)
        current.ping.complete(error: nil)
        await session.disconnect()
    }

    @Test("Samsung writes leave both the quiet interval and the pending pong deadline running")
    func successfulSamsungWritesDoNotKeepSilentSocketAlive() async throws {
        let tv = try documentationTV(address: "192.0.2.53", reportedDeviceID: "synthetic-silent-tv")
        let socket = SamsungPeerFixture()
        let clock = ManualRemoteSessionClock()
        let driver = SamsungLivenessDriver(tv: tv, sockets: [socket])
        let session = makeTestSession(
            driver: driver, clock: clock,
            configuration: testConfiguration(reconnectDelays: [], healthCheckInterval: .seconds(5)))
        await session.connect(to: tv.connectionTarget)

        let response = socket.liveness.lastPeerResponse
        try await session.send(.up)
        try await session.send(.down)
        try await advanceSamsungPolls(clock)
        try await socket.ping.waitForCallback()
        try await session.send(.left)
        try await session.send(.right)
        #expect(socket.liveness.lastPeerResponse.sequence == response.sequence)
        #expect(await driver.sentCommands == [.up, .down, .left, .right])

        try await clock.changes.wait { await clock.pendingSleeps.contains(.seconds(5)) }
        try await resume(clock: clock, duration: .seconds(3))
        try await waitForState(session, .offline)
        socket.ping.complete(error: nil)
        await session.disconnect()
    }

    @Test("Samsung pongs keep the socket connected while port-8001 power reads expire")
    func samsungPongSurvivesMetadataExpiry() async throws {
        let base = try documentationTV(address: "192.0.2.54", reportedDeviceID: "synthetic-metadata-tv")
        let powered = base.applying(
            TVSessionObservation(stableDeviceKey: base.stableDeviceKey, powerState: .on))
        let socket = SamsungPeerFixture()
        let clock = ManualRemoteSessionClock()
        let driver = SamsungLivenessDriver(tv: powered, sockets: [socket], stallsObservation: true)
        let session = makeTestSession(
            driver: driver, clock: clock,
            configuration: testConfiguration(reconnectDelays: [], healthCheckInterval: .seconds(5)))
        await session.connect(to: powered.connectionTarget)

        for poll in 1...2 {
            let previousResponse = socket.liveness.lastPeerResponse
            try await advanceSamsungPolls(clock)
            try await socket.ping.waitForCallback()
            try await driver.changes.wait { await driver.observationCalls == poll }
            try await clock.changes.wait { await clock.pendingSleeps.filter { $0 == .seconds(3) }.count == 2 }
            socket.ping.complete(error: nil)
            try await clock.changes.wait {
                let pending = await clock.pendingSleeps
                return socket.liveness.lastPeerResponse.sequence > previousResponse.sequence
                    && pending.filter { $0 == .seconds(3) }.count == 1
            }
            try await resume(clock: clock, duration: .seconds(3))
            try await driver.changes.wait { await driver.expiredObservations == poll }
            try await waitForState(session, .connected(base))
        }
        #expect(!socket.liveness.isClosed)
        try await session.send(.select)
        #expect(await driver.sentCommands == [.select])
        await session.disconnect()
    }

    private func advanceSamsungPolls(_ clock: ManualRemoteSessionClock) async throws {
        try await clock.changes.wait { await clock.pendingSleeps.filter { $0 == .seconds(5) }.count == 2 }
        try await resume(clock: clock, duration: .seconds(5))
        try await resume(clock: clock, duration: .seconds(5))
    }

    @MainActor
    @Test("The observable store exposes its matching initial state synchronously")
    func storeProjectsMatchingInitialStateSynchronously() throws {
        let television = try testTV(
            address: "192.168.10.20",
            reportedDeviceID: "fixture-samsung",
            model: "Q70AA"
        )
        let initialState = RemoteSessionState.connected(television)
        let driver = MockRemoteSessionDriver(outcomes: [])

        let store = RemoteSessionStore(
            controller: makeTestSession(driver: driver, initialState: initialState),
            initialState: initialState
        )

        #expect(store.state == initialState)
        #expect(store.connectedTV == television)
        #expect(store.lastConnectedTV == television)
        #expect(store.hasInitiatedConnection)
    }

    @MainActor
    @Test("A delayed saved query cannot replace an in-progress manual connection")
    func delayedRestorationDoesNotReplaceManualConnection() async throws {
        let driver = SuspendedRemoteSessionDriver(announcesPairing: true)
        let store = RemoteSessionStore(controller: makeTestSession(driver: driver))
        let restoration = SavedTVRestorationCoordinator()
        let savedTV = SavedTV(
            reportedDeviceID: "saved-tv",
            displayName: "Living Room",
            modelName: "Q70AA",
            firmwareVersion: nil,
            lastKnownAddress: "192.168.10.21"
        )
        var starts = driver.connectionStarts.makeAsyncIterator()
        let manualConnection = Task { @MainActor in
            await store.connect(to: "192.168.10.20")
        }
        trackTestTask(manualConnection)
        try #require(await starts.next() != nil)
        try await waitForObservedState { store.state == .pairing }
        var restorationConnections = 0

        await restoration.restore(
            from: [savedTV],
            skipBecauseConnectionWasInitiated: store.hasInitiatedConnection
        ) { _ in
            restorationConnections += 1
        }

        #expect(restorationConnections == 0)
        #expect(await driver.connectionStartCount == 1)
        manualConnection.cancel()
        await manualConnection.value
        try await waitForObservedState { store.state == .offline }
        #expect(await driver.connectionStartCount == 1)
    }

    @Test("A Sony discovery never enters the Samsung session driver")
    func rejectsTargetForDifferentDriverBrand() async throws {
        let address = try PrivateIPv4Address("192.168.10.20")
        let samsungTV = try testTV(
            address: address.rawValue,
            reportedDeviceID: "synthetic-samsung",
            model: "TEST_SAMSUNG"
        )
        let driver = MockRemoteSessionDriver(
            outcomes: [.success(tv: samsungTV, announcesPairing: false)]
        )
        let controller = makeTestSession(driver: driver)
        let sonyTarget = TVConnectionTarget(
            brand: .sony,
            reportedDeviceID: "synthetic-sony",
            address: address,
            controlPort: 6466
        )

        await controller.connect(to: sonyTarget)

        #expect(await controller.state == .unsupported)
        #expect(await driver.connectCallCount == 0)
    }

    @Test("A same-brand target reaches the driver with identity and control port intact")
    func preservesFullConnectionTargetForDriver() async throws {
        let tv = try testTV(
            address: "192.168.10.20",
            reportedDeviceID: "synthetic-tv",
            model: "TEST_MODEL"
        )
        let driver = MockRemoteSessionDriver(
            outcomes: [.success(tv: tv, announcesPairing: false)]
        )
        let controller = makeTestSession(driver: driver)
        let target = TVConnectionTarget(
            brand: .samsung,
            reportedDeviceID: "discovered-identity",
            address: tv.address,
            controlPort: 9_999
        )

        await controller.connect(to: target)

        #expect(await driver.presentedTargets == [target])
        #expect(await controller.state == .connected(tv))
    }

    @Test("A mismatched target cancels an active connection and cannot reconnect it")
    func mismatchCancelsActiveConnectionAndClearsReconnectTarget() async throws {
        let driver = SuspendedRemoteSessionDriver()
        let controller = makeTestSession(driver: driver)
        var starts = driver.connectionStarts.makeAsyncIterator()
        let initialConnection = Task {
            await controller.connect(to: "192.168.10.20")
        }
        trackTestTask(initialConnection)
        try #require(await starts.next() != nil)
        let sonyTarget = TVConnectionTarget(
            brand: .sony,
            reportedDeviceID: "synthetic-sony",
            address: try PrivateIPv4Address("192.168.10.21"),
            controlPort: 6466
        )

        await controller.connect(to: sonyTarget)
        await initialConnection.value
        await controller.networkReachabilityChanged(isReachable: false)
        await controller.networkReachabilityChanged(isReachable: true)

        #expect(await driver.cancelledConnectionCount == 1)
        #expect(await driver.connectionStartCount == 1)
        #expect(await controller.state == .unsupported)
    }

    @MainActor
    @Test("The observable store projects actor state for SwiftUI")
    func storeProjectsSessionState() async throws {
        let tv = try testTV(
            address: "192.168.10.20", reportedDeviceID: "synthetic-tv-a", model: "TEST_MODEL_A")
        let driver = MockRemoteSessionDriver(
            outcomes: [.success(tv: tv, announcesPairing: false)]
        )
        let store = RemoteSessionStore(controller: makeTestSession(driver: driver))

        await store.connect(to: tv.address.rawValue)
        try await waitForObservedState { store.state == .connected(tv) }

        #expect(store.connectedTV == tv)
        #expect(store.lastConnectedTV == tv)
        #expect(store.canSendCommands)
    }

    @MainActor
    @Test("The observable store waits for the reconnect sequence to succeed")
    func storeWaitsForEventualConnection() async throws {
        let tv = try testTV(
            address: "192.168.10.20", reportedDeviceID: "synthetic-tv-a", model: "TEST_MODEL_A")
        let clock = ManualRemoteSessionClock()
        let driver = MockRemoteSessionDriver(
            outcomes: [
                .failure(.offline),
                .success(tv: tv, announcesPairing: false),
            ]
        )
        let controller = makeTestSession(
            driver: driver,
            clock: clock,
            configuration: testConfiguration(
                connectionTimeout: .seconds(5),
                reconnectDelays: [.seconds(4)]
            )
        )
        let store = RemoteSessionStore(controller: controller, connectionWaitClock: clock)

        let connection = Task {
            try await store.connectAndWait(
                to: tv.address.rawValue,
                timeout: .seconds(30)
            )
        }
        trackTestTask(connection)
        try await resume(clock: clock, duration: .seconds(4))
        let connectedTV = try await connection.value

        #expect(connectedTV == tv)
        #expect(await driver.connectCallCount == 2)
    }

    @MainActor
    @Test("A saved-target wait ignores a connected state from the previous TV")
    func storeTargetWaitIgnoresPreviousTV() async throws {
        let previousTV = try testTV(
            address: "192.168.10.20",
            reportedDeviceID: "previous-tv",
            model: "PREVIOUS"
        )
        let selectedTV = try testTV(
            address: "192.168.10.21",
            reportedDeviceID: "selected-tv",
            model: "SELECTED"
        )
        let driver = MockRemoteSessionDriver(
            outcomes: [
                .success(tv: previousTV, announcesPairing: false),
                .success(tv: selectedTV, announcesPairing: false),
            ]
        )
        let store = RemoteSessionStore(
            controller: makeTestSession(driver: driver), connectionWaitClock: ManualRemoteSessionClock())
        await store.connect(to: previousTV.connectionTarget)
        try await waitForObservedState { store.connectedTV == previousTV }

        let result = try await store.connectAndWait(
            to: selectedTV.connectionTarget,
            timeout: .seconds(2)
        )

        #expect(result == selectedTV)
        // The store projects controller state asynchronously; wait for that projection.
        try await waitForObservedState { store.connectedTV == selectedTV }
        #expect(store.connectedTV == selectedTV)
    }

    @MainActor
    @Test("The observable store timeout cancels a suspended initial connection")
    func storeConnectionWaitTimesOut() async throws {
        let clock = ManualRemoteSessionClock()
        let driver = SuspendedRemoteSessionDriver()
        let controller = makeTestSession(
            driver: driver,
            clock: clock,
            configuration: testConfiguration(
                connectionTimeout: .seconds(5),
                reconnectDelays: []
            )
        )
        let store = RemoteSessionStore(controller: controller, connectionWaitClock: clock)
        var starts = driver.connectionStarts.makeAsyncIterator()

        let connection = Task {
            try await store.connectAndWait(
                to: "192.168.10.20",
                timeout: .seconds(2)
            )
        }
        trackTestTask(connection)
        try #require(await starts.next() != nil)
        try await resume(clock: clock, duration: .seconds(2))

        await #expect(throws: RemoteSessionControllerError.timedOut(.connect)) {
            try await connection.value
        }
        #expect(await driver.cancelledConnectionCount == 1)
    }

    @MainActor
    @Test("Cancelling the observable store wait cancels its initial connection")
    func cancellingStoreConnectionWaitStopsConnection() async throws {
        let driver = SuspendedRemoteSessionDriver()
        let store = RemoteSessionStore(
            controller: makeTestSession(driver: driver), connectionWaitClock: ManualRemoteSessionClock())
        var starts = driver.connectionStarts.makeAsyncIterator()

        let connection = Task {
            try await store.connectAndWait(
                to: "192.168.10.20",
                timeout: .seconds(30)
            )
        }
        trackTestTask(connection)
        try #require(await starts.next() != nil)
        connection.cancel()

        await #expect(throws: CancellationError.self) {
            try await connection.value
        }
        #expect(await driver.cancelledConnectionCount == 1)
    }

    @MainActor
    @Test("The observable store clears its remembered TV on disconnect and forget")
    func storeClearsRememberedTV() async throws {
        let tv = try testTV(
            address: "192.168.10.20", reportedDeviceID: "synthetic-tv-a", model: "TEST_MODEL_A")
        let driver = MockRemoteSessionDriver(
            outcomes: [
                .success(tv: tv, announcesPairing: false),
                .success(tv: tv, announcesPairing: false),
            ]
        )
        let store = RemoteSessionStore(controller: makeTestSession(driver: driver))

        await store.connect(to: tv.address.rawValue)
        try await waitForObservedState { store.state == .connected(tv) }
        await store.disconnect()
        try await waitForObservedState { store.state == .idle }
        #expect(store.lastConnectedTV == nil)

        await store.connect(to: tv.address.rawValue)
        try await waitForObservedState { store.state == .connected(tv) }
        try await store.forgetPairing(for: tv.address.rawValue)
        try await waitForObservedState { store.state == .idle }
        #expect(store.lastConnectedTV == nil)
    }

    /// A failed credential-only removal must not project a failure or drop the active remote.
    @MainActor
    @Test("Credential-only removal failure preserves the active session")
    func credentialRemovalFailurePreservesActiveSession() async throws {
        let tv = try testTV(
            address: "192.168.10.20",
            reportedDeviceID: "synthetic-tv-a",
            model: "TEST_MODEL_A"
        )
        let driver = CredentialRemovalFailureDriver(tv: tv)
        let store = RemoteSessionStore(controller: makeTestSession(driver: driver))

        await store.connect(to: tv.address.rawValue)
        try await waitForObservedState { store.state == .connected(tv) }
        await #expect(throws: SyntheticForgetError.self) {
            try await store.removePairingCredential(
                for: "192.168.10.21",
                reportedDeviceID: "another-tv",
                brand: .sony
            )
        }

        #expect(store.state == .connected(tv))
        #expect(store.lastConnectedTV == tv)
        #expect(store.canSendCommands)
        try await store.send(.volumeUp)
        #expect(await driver.commands == [.volumeUp])
    }

    @MainActor
    @Test("An immediate disconnect rejects a queued connected projection")
    func immediateDisconnectDoesNotRestoreRememberedTV() async throws {
        let tv = try testTV(
            address: "192.168.10.20", reportedDeviceID: "synthetic-tv-a", model: "TEST_MODEL_A")
        let projectionGate = ControlledStateProjectionGate()
        let driver = MockRemoteSessionDriver(
            outcomes: [.success(tv: tv, announcesPairing: false)]
        )
        let store = RemoteSessionStore(
            controller: makeTestSession(driver: driver),
            beforeProjectingState: { state in
                await projectionGate.waitBeforeProjection(of: state)
            }
        )
        var connectedProjections = projectionGate.connectedProjections.makeAsyncIterator()

        await store.connect(to: tv.address.rawValue)
        try #require(await connectedProjections.next() != nil)
        await store.disconnect(clearRememberedTV: false)
        await projectionGate.releaseConnectedProjection()
        try await waitForObservedState { store.state == .idle }

        #expect(store.lastConnectedTV == nil)
        #expect(!store.canSendCommands)
    }

    @MainActor
    @Test("Reconnect rejects an older connected projection before accepting the new TV")
    func reconnectRejectsStaleConnectedProjection() async throws {
        let oldTV = try testTV(
            address: "192.168.10.20", reportedDeviceID: "synthetic-tv-a", model: "OLD_MODEL")
        let newTV = try testTV(
            address: "192.168.10.21", reportedDeviceID: "synthetic-tv-b", model: "NEW_MODEL")
        let projectionGate = ControlledStateProjectionGate()
        let driver = MockRemoteSessionDriver(
            outcomes: [
                .success(tv: oldTV, announcesPairing: false),
                .success(tv: newTV, announcesPairing: false),
            ]
        )
        let store = RemoteSessionStore(
            controller: makeTestSession(driver: driver),
            beforeProjectingState: { state in
                await projectionGate.waitBeforeProjection(of: state)
            }
        )
        var connectedProjections = projectionGate.connectedProjections.makeAsyncIterator()

        await store.connect(to: oldTV.address.rawValue)
        try #require(await connectedProjections.next() != nil)
        await store.disconnect(clearRememberedTV: false)
        await store.connect(to: newTV.address.rawValue)

        await projectionGate.releaseConnectedProjection()
        try #require(await connectedProjections.next() != nil)
        #expect(store.lastConnectedTV == nil)

        await projectionGate.releaseConnectedProjection()
        try await waitForObservedState { store.state == .connected(newTV) }
        #expect(store.lastConnectedTV == newTV)
    }

    @MainActor
    @Test("Setup cancellation can close the socket without forgetting the last TV")
    func storeCanRetainLastTVWhileDisconnecting() async throws {
        let tv = try testTV(
            address: "192.168.10.20", reportedDeviceID: "synthetic-tv-a", model: "TEST_MODEL_A")
        let driver = MockRemoteSessionDriver(
            outcomes: [.success(tv: tv, announcesPairing: false)]
        )
        let store = RemoteSessionStore(controller: makeTestSession(driver: driver))
        await store.connect(to: tv.address.rawValue)
        try await waitForObservedState { store.state == .connected(tv) }

        await store.disconnect(clearRememberedTV: false)
        try await waitForObservedState { store.state == .idle }

        #expect(store.state == .idle)
        #expect(store.lastConnectedTV == tv)
        #expect(!store.canSendCommands)
    }

    @Test("Forgetting pairing clears the session before removing its credential")
    func forgetPairingClearsSession() async throws {
        let driver = MockRemoteSessionDriver(outcomes: [.failure(.denied)])
        let session = makeTestSession(driver: driver)

        await session.connect(to: "192.168.10.20")
        try await session.forgetPairing(for: "192.168.10.20")

        #expect(await session.state == .idle)
        #expect(await driver.forgottenAddresses == ["192.168.10.20"])
    }

    @Test("Forgetting pairing disables commands before credential deletion completes")
    func forgetPairingClosesCommandBoundaryBeforeDeletion() async throws {
        let tv = try testTV(
            address: "192.168.10.20", reportedDeviceID: "synthetic-tv-a", model: "TEST_MODEL_A")
        let driver = SuspendedForgetRemoteSessionDriver(tv: tv)
        let session = makeTestSession(driver: driver)
        await session.connect(to: tv.address.rawValue)
        var starts = driver.forgetStarts.makeAsyncIterator()

        let forgetting = Task {
            try await session.forgetPairing(for: tv.address.rawValue)
        }
        trackTestTask(forgetting)
        try #require(await starts.next() != nil)

        #expect(await session.state == .idle)
        do {
            try await session.send(.select)
            Issue.record("Expected commands to be rejected while pairing is removed")
        } catch {
            #expect(error as? RemoteSessionControllerError == .notConnected)
        }

        await driver.failForget()
        do {
            try await forgetting.value
            Issue.record("Expected credential deletion to fail")
        } catch {
            #expect(error is SyntheticForgetError)
        }
        #expect(await session.state == .failed(.unexpected))
    }

    @Test("A later connection waits for pairing removal to finish")
    func connectionIsSerializedAfterPairingRemoval() async throws {
        let tv = try testTV(
            address: "192.168.10.20", reportedDeviceID: "synthetic-tv-a", model: "TEST_MODEL_A")
        let driver = SuspendedForgetRemoteSessionDriver(tv: tv)
        let session = makeTestSession(driver: driver)
        await session.connect(to: tv.address.rawValue)
        var starts = driver.forgetStarts.makeAsyncIterator()

        let forgetting = Task {
            try await session.forgetPairing(for: tv.address.rawValue)
        }
        trackTestTask(forgetting)
        try #require(await starts.next() != nil)
        let reconnecting = Task {
            await session.connect(to: tv.address.rawValue)
        }
        trackTestTask(reconnecting)

        await driver.completeForget()
        try await forgetting.value
        await reconnecting.value
        #expect(await driver.connectCallCount == 2)
        #expect(await driver.callLog == ["connect", "forget-start", "forget-finish", "connect"])
        #expect(await session.state == .connected(tv))
    }

    @Test("Pairing removal excludes connections throughout teardown")
    func pairingRemovalExcludesConnectionsDuringTeardown() async throws {
        let tv = try testTV(
            address: "192.168.10.20", reportedDeviceID: "synthetic-tv-a", model: "TEST_MODEL_A")
        let driver = ControlledPairingRemovalDriver(tv: tv)
        let session = makeTestSession(driver: driver)
        await session.connect(to: tv.address.rawValue)
        var disconnectStarts = driver.disconnectStarts.makeAsyncIterator()
        var forgetStarts = driver.forgetStarts.makeAsyncIterator()

        let firstRemoval = Task {
            try await session.forgetPairing(for: tv.address.rawValue)
        }
        trackTestTask(firstRemoval)
        try #require(await disconnectStarts.next() != nil)
        let reconnecting = Task {
            await session.connect(to: tv.address.rawValue)
        }
        trackTestTask(reconnecting)

        await driver.completeDisconnect()
        try #require(await forgetStarts.next() != nil)
        #expect(
            await driver.callLog == [
                "connect", "disconnect-start", "disconnect-finish", "forget-start",
            ]
        )
        await driver.completeForget()
        try await firstRemoval.value
        await reconnecting.value

        #expect(
            await driver.callLog == [
                "connect", "disconnect-start", "disconnect-finish", "forget-start", "forget-finish",
                "connect",
            ]
        )
    }

    @Test("Cancelling pairing removal during teardown releases the recovery barrier")
    func cancellationDuringTeardownReleasesPairingRemovalBarrier() async throws {
        let tv = try testTV(
            address: "192.168.10.20", reportedDeviceID: "synthetic-tv-a", model: "TEST_MODEL_A")
        let driver = ControlledPairingRemovalDriver(tv: tv)
        let session = makeTestSession(driver: driver)
        await session.connect(to: tv.address.rawValue)
        var disconnectStarts = driver.disconnectStarts.makeAsyncIterator()

        let removal = Task {
            try await session.forgetPairing(for: tv.address.rawValue)
        }
        trackTestTask(removal)
        try #require(await disconnectStarts.next() != nil)
        removal.cancel()
        await #expect(throws: CancellationError.self) {
            try await removal.value
        }
        await driver.completeDisconnect()

        await session.connect(to: tv.address.rawValue)
        #expect(await session.state == .connected(tv))
        #expect(
            await driver.callLog == [
                "connect", "disconnect-start", "disconnect-finish", "connect",
            ]
        )
    }

    @Test("Pairing removal never overlaps a timed-out driver teardown")
    func pairingRemovalStopsWhenTeardownTimesOut() async throws {
        let tv = try testTV(
            address: "192.168.10.20", reportedDeviceID: "synthetic-tv-a", model: "TEST_MODEL_A")
        let clock = ManualRemoteSessionClock()
        let driver = ControlledPairingRemovalDriver(tv: tv)
        let session = makeTestSession(
            driver: driver,
            clock: clock,
            configuration: testConfiguration(
                disconnectTimeout: .seconds(4),
                reconnectDelays: []
            )
        )
        await session.connect(to: tv.address.rawValue)
        var disconnectStarts = driver.disconnectStarts.makeAsyncIterator()

        let removal = Task {
            try await session.forgetPairing(for: tv.address.rawValue)
        }
        trackTestTask(removal)
        try #require(await disconnectStarts.next() != nil)
        try await resume(clock: clock, duration: .seconds(4))
        await #expect(throws: RemoteSessionControllerError.timedOut(.disconnect)) {
            try await removal.value
        }
        #expect(await driver.callLog == ["connect", "disconnect-start"])

        await driver.completeDisconnect()
        try await driver.changes.wait {
            await driver.callLog == ["connect", "disconnect-start", "disconnect-finish"]
        }
        var forgetStarts = driver.forgetStarts.makeAsyncIterator()
        let retry = Task {
            try await session.forgetPairing(for: tv.address.rawValue)
        }
        trackTestTask(retry)
        try #require(await forgetStarts.next() != nil)
        await driver.completeForget()
        try await retry.value
    }

    @Test("Repeated pairing removal waits for the first teardown and deletion")
    func repeatedPairingRemovalIsSerialized() async throws {
        let tv = try testTV(
            address: "192.168.10.20", reportedDeviceID: "synthetic-tv-a", model: "TEST_MODEL_A")
        let driver = ControlledPairingRemovalDriver(tv: tv)
        let session = makeTestSession(driver: driver)
        await session.connect(to: tv.address.rawValue)
        var disconnectStarts = driver.disconnectStarts.makeAsyncIterator()
        var forgetStarts = driver.forgetStarts.makeAsyncIterator()

        let firstRemoval = Task {
            try await session.forgetPairing(for: tv.address.rawValue)
        }
        trackTestTask(firstRemoval)
        try #require(await disconnectStarts.next() != nil)
        let secondRemoval = Task {
            try await session.forgetPairing(for: tv.address.rawValue)
        }
        trackTestTask(secondRemoval)

        await driver.completeDisconnect()
        try #require(await forgetStarts.next() != nil)
        #expect(await driver.callLog.filter { $0 == "forget-start" }.count == 1)
        await driver.completeForget()
        try await firstRemoval.value

        try #require(await forgetStarts.next() != nil)
        await driver.completeForget()
        try await secondRemoval.value

        #expect(
            await driver.callLog == [
                "connect", "disconnect-start", "disconnect-finish",
                "forget-start", "forget-finish", "forget-start", "forget-finish",
            ]
        )
    }

    @Test("A stalled pairing removal bounds waiters without overlapping destructive work")
    func pairingRemovalTimeoutKeepsDestructiveWorkSerialized() async throws {
        let tv = try testTV(
            address: "192.168.10.20", reportedDeviceID: "synthetic-tv-a", model: "TEST_MODEL_A")
        let clock = ManualRemoteSessionClock()
        let driver = ControlledPairingRemovalDriver(tv: tv)
        let session = makeTestSession(
            driver: driver,
            clock: clock,
            configuration: testConfiguration(
                pairingRemovalTimeout: .seconds(4),
                reconnectDelays: []
            )
        )
        var forgetStarts = driver.forgetStarts.makeAsyncIterator()

        let forgetting = Task {
            try await session.forgetPairing(for: tv.address.rawValue)
        }
        trackTestTask(forgetting)
        try #require(await forgetStarts.next() != nil)

        try await resume(clock: clock, duration: .seconds(4))
        await #expect(throws: RemoteSessionControllerError.timedOut(.forgetPairing)) {
            try await forgetting.value
        }

        let retryingRemoval = Task {
            try await session.forgetPairing(for: tv.address.rawValue)
        }
        trackTestTask(retryingRemoval)
        let reconnecting = Task {
            await session.connect(to: tv.address.rawValue)
        }
        trackTestTask(reconnecting)
        try await clock.changes.wait {
            await clock.pendingSleeps.filter { $0 == .seconds(4) }.count == 2
        }
        try await resume(clock: clock, duration: .seconds(4))
        try await resume(clock: clock, duration: .seconds(4))
        await #expect(throws: RemoteSessionControllerError.timedOut(.forgetPairing)) {
            try await retryingRemoval.value
        }
        await reconnecting.value

        #expect(await session.state == .failed(.timedOut(.forgetPairing)))
        #expect(await driver.callLog == ["forget-start"])
        await driver.completeForget()
        try await driver.changes.wait { await driver.callLog == ["forget-start", "forget-finish"] }

        let successfulRetry = Task {
            try await session.forgetPairing(for: tv.address.rawValue)
        }
        trackTestTask(successfulRetry)
        try #require(await forgetStarts.next() != nil)
        await driver.completeForget()
        try await successfulRetry.value

        await session.connect(to: tv.address.rawValue)
        #expect(await session.state == .connected(tv))
        #expect(
            await driver.callLog == [
                "forget-start", "forget-finish", "forget-start", "forget-finish", "connect",
            ]
        )
    }

    @Test("Cancelling pairing removal releases a waiting connection without stale failure")
    func cancelledPairingRemovalAllowsRecovery() async throws {
        let tv = try testTV(
            address: "192.168.10.20", reportedDeviceID: "synthetic-tv-a", model: "TEST_MODEL_A")
        let driver = SuspendedForgetRemoteSessionDriver(tv: tv)
        let session = makeTestSession(driver: driver)
        await session.connect(to: tv.address.rawValue)
        var starts = driver.forgetStarts.makeAsyncIterator()

        let forgetting = Task {
            try await session.forgetPairing(for: tv.address.rawValue)
        }
        trackTestTask(forgetting)
        try #require(await starts.next() != nil)
        let reconnecting = Task {
            await session.connect(to: tv.address.rawValue)
        }
        trackTestTask(reconnecting)
        forgetting.cancel()

        await #expect(throws: CancellationError.self) {
            try await forgetting.value
        }
        await reconnecting.value
        #expect(await driver.cancelledForgetCount == 1)
        #expect(await session.state == .connected(tv))
    }

    @Test("A first connection publishes connecting, pairing, and connected states")
    func initialConnectionPublishesTruthfulStates() async throws {
        let tv = try testTV(
            address: "192.168.10.20", reportedDeviceID: "synthetic-tv-a", model: "TEST_MODEL_A")
        let driver = MockRemoteSessionDriver(
            outcomes: [.success(tv: tv, announcesPairing: true)]
        )
        let session = makeTestSession(driver: driver)
        let states = await session.states()
        let recordedStates = Task {
            var values: [RemoteSessionState] = []
            for await state in states {
                values.append(state)
                if state == .connected(tv) { break }
            }
            return values
        }
        trackTestTask(recordedStates)

        await session.connect(to: tv.address.rawValue)

        #expect(await session.state == .connected(tv))
        #expect(await recordedStates.value == [.idle, .connecting, .pairing, .connected(tv)])
        #expect(await driver.maximumActiveConnectionCount == 1)
    }

    @Test("Connected sessions forward validated text without exposing its contents")
    func connectedSessionSendsText() async throws {
        let tv = try testTV(
            address: "192.168.10.20", reportedDeviceID: "synthetic-tv-a", model: "TEST_MODEL_A")
        let driver = MockRemoteSessionDriver(
            outcomes: [.success(tv: tv, announcesPairing: false)]
        )
        let session = makeTestSession(driver: driver)
        await session.connect(to: tv.address.rawValue)

        try await session.sendText(RemoteTextInput("Håfa"))

        #expect(await driver.sentTextCharacterCounts == [4])
        #expect(await session.state == .connected(tv))
    }

    @Test("Text input is rejected when the TV is offline")
    func offlineSessionRejectsText() async throws {
        let session = makeTestSession(driver: MockRemoteSessionDriver(outcomes: []))

        await #expect(throws: RemoteSessionControllerError.notConnected) {
            try await session.sendText(RemoteTextInput("Håfa"))
        }
    }

    @Test("Cancelling text delivery preserves the connected session")
    func callerCancellationStopsTextWithoutLosingSession() async throws {
        let tv = try testTV(
            address: "192.168.10.20", reportedDeviceID: "synthetic-tv-a", model: "TEST_MODEL_A")
        let driver = SuspendedTextRemoteSessionDriver(tv: tv)
        let session = makeTestSession(driver: driver)
        await session.connect(to: tv.address.rawValue)
        var starts = driver.textStarts.makeAsyncIterator()

        let sending = Task {
            try await session.sendText(RemoteTextInput("Håfa"))
        }
        trackTestTask(sending)
        try #require(await starts.next() != nil)
        sending.cancel()

        await #expect(throws: CancellationError.self) {
            try await sending.value
        }
        #expect(await session.state == .connected(tv))
        try await driver.changes.wait { await driver.cancelledTextCount == 1 }
        #expect(await driver.cancelledTextCount == 1)
    }

    @Test("An unavailable text destination goes offline and reconnects on schedule")
    func unavailableTextSendSchedulesReconnect() async throws {
        let tv = try testTV(
            address: "192.168.10.20", reportedDeviceID: "synthetic-tv-a", model: "TEST_MODEL_A")
        let clock = ManualRemoteSessionClock()
        let driver = MockRemoteSessionDriver(
            outcomes: [
                .success(tv: tv, announcesPairing: false),
                .success(tv: tv, announcesPairing: false),
            ],
            textSendError: .unavailable
        )
        let session = makeTestSession(
            driver: driver,
            clock: clock,
            configuration: testConfiguration(reconnectDelays: [.seconds(5)])
        )
        await session.connect(to: tv.address.rawValue)

        await #expect(throws: SamsungConnectionError.unavailable) {
            try await session.sendText(RemoteTextInput("Håfa"))
        }
        #expect(await session.state == .reconnecting(attempt: 1))

        try await resume(clock: clock, duration: .seconds(5))
        try await waitForState(session, .connected(tv))
        #expect(await driver.connectCallCount == 2)
        #expect(await session.state == .connected(tv))
    }

    @Test("Denied pairing is distinct from an offline TV")
    func deniedPairingHasDedicatedState() async {
        let driver = MockRemoteSessionDriver(outcomes: [.failure(.denied)])
        let session = makeTestSession(driver: driver)

        await session.connect(to: "192.168.10.20")

        #expect(await session.state == .denied)
    }

    @Test("A rejected saved pairing retains its distinct recovery state")
    func rejectedSavedPairingHasDedicatedState() async {
        let driver = MockRemoteSessionDriver(outcomes: [.failure(.savedPairingRejected)])
        let session = makeTestSession(driver: driver)

        await session.connect(to: "192.168.10.20")

        #expect(await session.state == .savedPairingRejected)
    }

    @Test("A changed TV certificate requires deliberate pairing repair")
    func changedCertificateHasDedicatedState() async {
        let driver = MockRemoteSessionDriver(outcomes: [.failure(.certificateChanged)])
        let session = makeTestSession(driver: driver)

        await session.connect(to: "192.168.10.20")

        #expect(await session.state == .certificateChanged)
    }

    @Test("A changed Vizio identity requires deliberate pairing repair")
    func changedVizioIdentityHasDedicatedState() async {
        let driver = MockRemoteSessionDriver(outcomes: [.failure(.vizioIdentityChanged)])
        let session = makeTestSession(driver: driver)

        await session.connect(to: "192.168.10.20")

        #expect(await session.state == .certificateChanged)
    }

    @Test("An unreadable Vizio identity response explains the recovery action")
    func unreadableVizioIdentityHasDedicatedFailure() async {
        let driver = MockRemoteSessionDriver(outcomes: [.failure(.vizioUnrecognizedDeviceInfo)])
        let session = makeTestSession(driver: driver)

        await session.connect(to: "192.168.10.20")

        #expect(await session.state == .failed(.unrecognizedDeviceInfo(.vizio)))
    }

    @Test("Unsupported token authentication has a dedicated state")
    func unsupportedTVHasDedicatedState() async {
        let driver = MockRemoteSessionDriver(outcomes: [.failure(.unsupported)])
        let session = makeTestSession(driver: driver)

        await session.connect(to: "192.168.10.20")

        #expect(await session.state == .unsupported)
    }

    @Test(
        "Sony protocol timeouts remain explicit and retry on schedule",
        arguments: [
            MockConnectionFailure.sonyPairingTimedOut,
            MockConnectionFailure.sonyRemoteHandshakeTimedOut,
        ])
    private func sonyTimeoutSchedulesReconnect(_ failure: MockConnectionFailure) async throws {
        let tv = try testTV(
            address: "192.168.10.20",
            reportedDeviceID: "synthetic-sony-tv",
            model: "Sony BRAVIA"
        )
        let clock = ManualRemoteSessionClock()
        let driver = MockRemoteSessionDriver(
            outcomes: [
                .failure(failure),
                .success(tv: tv, announcesPairing: false),
            ]
        )
        let session = makeTestSession(
            driver: driver,
            clock: clock,
            configuration: testConfiguration(reconnectDelays: [.seconds(2)])
        )

        await session.connect(to: tv.address.rawValue)

        #expect(await session.state == .reconnecting(attempt: 1))
        try await resume(clock: clock, duration: .seconds(2))
        try await waitForState(session, .connected(tv))
        #expect(await driver.connectCallCount == 2)
    }

    @Test("Reconnect attempts stop after the configured bound")
    func reconnectAttemptsAreBounded() async throws {
        let clock = ManualRemoteSessionClock()
        let driver = MockRemoteSessionDriver(
            outcomes: [.failure(.offline), .failure(.offline), .failure(.offline)]
        )
        let configuration = testConfiguration(reconnectDelays: [.seconds(1), .seconds(2)])
        let session = makeTestSession(
            driver: driver,
            clock: clock,
            configuration: configuration
        )

        await session.connect(to: "192.168.10.20")
        #expect(await session.state == .reconnecting(attempt: 1))

        try await resume(clock: clock, duration: .seconds(1))
        try await driver.changes.wait { await driver.connectCallCount == 2 }
        try await resume(clock: clock, duration: .seconds(2))
        try await driver.changes.wait { await driver.connectCallCount == 3 }
        try await waitForState(session, .offline)
        try await clock.changes.wait { await clock.pendingSleeps.isEmpty }

        #expect(await session.state == .offline)
        #expect(await driver.connectCallCount == 3)
        #expect(await clock.pendingSleeps.isEmpty)
    }

    @Test("One transient health failure keeps the remote connected", .timeLimit(.minutes(1)))
    func transientHealthFailureKeepsSessionConnected() async throws {
        let tv = try testTV(
            address: "192.168.10.20",
            reportedDeviceID: "synthetic-tv-a",
            model: "TEST_MODEL_A"
        )
        let clock = ManualRemoteSessionClock()
        let driver = MockRemoteSessionDriver(
            outcomes: [.success(tv: tv, announcesPairing: false)],
            healthFailures: [.unavailable]
        )
        let session = makeTestSession(
            driver: driver,
            clock: clock,
            configuration: testConfiguration(
                reconnectDelays: [.seconds(2)],
                healthCheckInterval: .seconds(5),
                healthCheckTimeout: .seconds(9),
                healthCheckRetryDelay: .seconds(3)
            )
        )

        await session.connect(to: tv.address.rawValue)
        try await resume(clock: clock, duration: .seconds(5))
        // The mock call begins before the controller handles its failure. Wait for
        // the durable retry registration, rather than racing a short polling deadline.
        // Three seconds uniquely identifies this retry; teardown uses one second.
        try await clock.changes.wait { await clock.pendingSleeps.contains(.seconds(3)) }

        #expect(await session.state == .connected(tv))
        #expect(await driver.healthCheckCallCount == 1)
        #expect(await driver.connectCallCount == 1)
        #expect(await driver.activeSessionDisconnectCallCount == 0)
        await session.disconnect()
    }

    /// Proves a long foreground session keeps one transport despite health probes and commands.
    @Test("Repeated idle probes and intermittent commands preserve one connection")
    func extendedForegroundUseKeepsOneSession() async throws {
        let tv = try testTV(
            address: "192.168.10.20",
            reportedDeviceID: "synthetic-tv-a",
            model: "TEST_MODEL_A"
        )
        let clock = ManualRemoteSessionClock()
        let driver = MockRemoteSessionDriver(
            outcomes: [.success(tv: tv, announcesPairing: false)]
        )
        let session = makeTestSession(
            driver: driver,
            clock: clock,
            configuration: testConfiguration(
                reconnectDelays: [.seconds(2)],
                healthCheckInterval: .seconds(5),
                healthCheckTimeout: .seconds(9)
            )
        )

        await session.connect(to: tv.address.rawValue)
        for probe in 1...20 {
            try await resume(clock: clock, duration: .seconds(5))
            try await driver.changes.wait { await driver.healthCheckCallCount == probe }
            if probe.isMultiple(of: 4) {
                try await session.send(.select)
            }
            #expect(await session.state == .connected(tv))
        }

        #expect(await driver.connectCallCount == 1)
        #expect(await driver.activeSessionDisconnectCallCount == 0)
        #expect(await driver.sentCommands == Array(repeating: .select, count: 5))
        await session.disconnect()
    }

    @Test("Two consecutive transient health failures confirm connection loss")
    func repeatedHealthFailuresReconnectProactively() async throws {
        let tv = try testTV(
            address: "192.168.10.20",
            reportedDeviceID: "synthetic-tv-a",
            model: "TEST_MODEL_A"
        )
        let clock = ManualRemoteSessionClock()
        let driver = MockRemoteSessionDriver(
            outcomes: [
                .success(tv: tv, announcesPairing: false),
                .success(tv: tv, announcesPairing: false),
            ],
            healthFailures: [.unavailable, .unavailable]
        )
        let session = makeTestSession(
            driver: driver,
            clock: clock,
            configuration: testConfiguration(
                reconnectDelays: [.seconds(2)],
                healthCheckInterval: .seconds(5),
                healthCheckTimeout: .seconds(9)
            )
        )

        await session.connect(to: tv.address.rawValue)
        try await resume(clock: clock, duration: .seconds(5))
        try await driver.changes.wait { await driver.healthCheckCallCount == 1 }
        #expect(await session.state == .connected(tv))

        try await resume(clock: clock, duration: .seconds(1))
        try await waitForState(session, .reconnecting(attempt: 1))
        try await driver.changes.wait { await driver.activeSessionDisconnectCallCount == 1 }
        #expect(await driver.healthCheckCallCount == 2)
        #expect(await driver.activeSessionDisconnectCallCount == 1)

        try await clock.changes.wait { await clock.pendingSleeps.contains(.seconds(2)) }
        try await resume(clock: clock, duration: .seconds(2))
        try await waitForState(session, .connected(tv))
        #expect(await driver.connectCallCount == 2)
        await session.disconnect()
    }

    @Test("One timed-out health probe stays connected while awaiting confirmation")
    func healthTimeoutKeepsSessionConnected() async throws {
        let tv = try testTV(
            address: "192.168.10.20",
            reportedDeviceID: "synthetic-tv-a",
            model: "TEST_MODEL_A"
        )
        let clock = ManualRemoteSessionClock()
        let driver = SuspendedHealthRemoteSessionDriver(televisions: [tv])
        let session = makeTestSession(
            driver: driver,
            clock: clock,
            configuration: testConfiguration(
                reconnectDelays: [.seconds(2)],
                healthCheckInterval: .seconds(5),
                healthCheckTimeout: .seconds(9)
            )
        )
        await session.connect(to: tv.address.rawValue)
        try await resume(clock: clock, duration: .seconds(5))
        var starts = driver.healthCheckStarts.makeAsyncIterator()
        try #require(await starts.next() != nil)

        try await resume(clock: clock, duration: .seconds(9))
        try await driver.changes.wait { await driver.cancelledHealthCheckCount == 1 }

        #expect(await session.state == .connected(tv))
        try await clock.changes.wait { await clock.pendingSleeps.contains(.seconds(1)) }
        #expect(!(await clock.pendingSleeps.contains(.seconds(2))))
        await session.disconnect()
    }

    @Test("A successful command resets health suspicion and the idle interval")
    func commandResetsHealthSuspicion() async throws {
        let tv = try testTV(
            address: "192.168.10.20",
            reportedDeviceID: "synthetic-tv-a",
            model: "TEST_MODEL_A"
        )
        let clock = ManualRemoteSessionClock()
        let driver = MockRemoteSessionDriver(
            outcomes: [.success(tv: tv, announcesPairing: false)],
            healthFailures: [.unavailable, .unavailable]
        )
        let session = makeTestSession(
            driver: driver,
            clock: clock,
            configuration: testConfiguration(
                reconnectDelays: [.seconds(2)],
                healthCheckInterval: .seconds(5),
                healthCheckTimeout: .seconds(9)
            )
        )

        await session.connect(to: tv.address.rawValue)
        try await resume(clock: clock, duration: .seconds(5))
        try await driver.changes.wait { await driver.healthCheckCallCount == 1 }
        try await clock.changes.wait { await clock.pendingSleeps.contains(.seconds(1)) }

        try await session.send(.select)
        try await clock.changes.wait {
            let sleeps = await clock.pendingSleeps
            return sleeps.contains(.seconds(5)) && !sleeps.contains(.seconds(1))
        }
        try await resume(clock: clock, duration: .seconds(5))
        try await driver.changes.wait { await driver.healthCheckCallCount == 2 }
        // The command reset suspicion, so the second failure registers a fresh one-second retry
        // instead of starting connection recovery.
        try await clock.changes.wait { await clock.pendingSleeps.contains(.seconds(1)) }

        #expect(await session.state == .connected(tv))
        #expect(await driver.sentCommands == [.select])
        #expect(await driver.activeSessionDisconnectCallCount == 0)
        await session.disconnect()
    }

    @Test("A definitive not-connected health result reconnects immediately")
    func definitiveHealthFailureReconnectsImmediately() async throws {
        let tv = try testTV(
            address: "192.168.10.20",
            reportedDeviceID: "synthetic-tv-a",
            model: "TEST_MODEL_A"
        )
        let clock = ManualRemoteSessionClock()
        let driver = MockRemoteSessionDriver(
            outcomes: [
                .success(tv: tv, announcesPairing: false),
                .success(tv: tv, announcesPairing: false),
            ],
            healthFailures: [.notConnected]
        )
        let session = makeTestSession(
            driver: driver,
            clock: clock,
            configuration: testConfiguration(
                reconnectDelays: [.seconds(2)],
                healthCheckInterval: .seconds(5),
                healthCheckTimeout: .seconds(9)
            )
        )

        await session.connect(to: tv.address.rawValue)
        try await resume(clock: clock, duration: .seconds(5))
        try await waitForState(session, .reconnecting(attempt: 1))
        try await driver.changes.wait { await driver.activeSessionDisconnectCallCount == 1 }

        #expect(await driver.healthCheckCallCount == 1)
        #expect(await driver.activeSessionDisconnectCallCount == 1)
        try await clock.changes.wait { await clock.pendingSleeps.contains(.seconds(2)) }
        await session.disconnect()
    }

    @Test("Backgrounding cancels a pending health check without a stale reconnect")
    func backgroundCancelsPendingHealthCheck() async throws {
        try await verifyPendingHealthCancellation(.background)
    }

    @Test("Disconnecting cancels a pending health check without a stale reconnect")
    func disconnectCancelsPendingHealthCheck() async throws {
        try await verifyPendingHealthCancellation(.disconnect)
    }

    @Test("Replacing a session cancels its pending health check without stale state")
    func replacementCancelsPendingHealthCheck() async throws {
        try await verifyPendingHealthCancellation(.replaceSession)
    }

    @Test("A command preempts a pending health probe without dropping the session")
    func commandPreemptsPendingHealthProbe() async throws {
        let tv = try testTV(
            address: "192.168.10.20",
            reportedDeviceID: "synthetic-tv-a",
            model: "TEST_MODEL_A"
        )
        let clock = ManualRemoteSessionClock()
        let driver = SuspendedHealthRemoteSessionDriver(televisions: [tv])
        let session = makeTestSession(
            driver: driver,
            clock: clock,
            configuration: testConfiguration(
                commandTimeout: .seconds(9),
                reconnectDelays: [.seconds(2)],
                healthCheckInterval: .seconds(5),
                healthCheckTimeout: .seconds(7)
            )
        )
        await session.connect(to: tv.address.rawValue)
        try await resume(clock: clock, duration: .seconds(5))
        var starts = driver.healthCheckStarts.makeAsyncIterator()
        try #require(await starts.next() != nil)

        try await session.send(.select)

        #expect(await driver.cancelledHealthCheckCount == 1)
        #expect(await driver.sentCommands == [.select])
        #expect(await session.state == .connected(tv))
        try await clock.changes.wait { await clock.pendingSleeps.contains(.seconds(5)) }
        #expect(!(await clock.pendingSleeps.contains(.seconds(2))))
        await session.disconnect()
    }

    private func verifyPendingHealthCancellation(
        _ action: PendingHealthCancellationAction
    ) async throws {
        let firstTV = try testTV(
            address: "192.168.10.20",
            reportedDeviceID: "synthetic-tv-a",
            model: "TEST_MODEL_A"
        )
        let secondTV = try testTV(
            address: "192.168.10.21",
            reportedDeviceID: "synthetic-tv-b",
            model: "TEST_MODEL_B"
        )
        let clock = ManualRemoteSessionClock()
        let driver = SuspendedHealthRemoteSessionDriver(televisions: [firstTV, secondTV])
        let session = makeTestSession(
            driver: driver,
            clock: clock,
            configuration: testConfiguration(
                reconnectDelays: [.seconds(2)],
                repeatsLastReconnectDelay: true,
                healthCheckInterval: .seconds(5),
                healthCheckTimeout: .seconds(9)
            )
        )
        await session.connect(to: firstTV.address.rawValue)
        try await resume(clock: clock, duration: .seconds(5))
        var starts = driver.healthCheckStarts.makeAsyncIterator()
        try #require(await starts.next() != nil)

        switch action {
        case .background:
            await session.applicationDidEnterBackground()
            #expect(await session.state == .offline)
        case .disconnect:
            await session.disconnect()
            #expect(await session.state == .idle)
        case .replaceSession:
            await session.connect(to: secondTV.address.rawValue)
            #expect(await session.state == .connected(secondTV))
        }

        try await driver.changes.wait { await driver.cancelledHealthCheckCount == 1 }
        #expect(!(await clock.pendingSleeps.contains(.seconds(2))))
        if action == .replaceSession {
            await session.disconnect()
        }
    }

    @Test("Foreground reconnect keeps trying at the capped delay until the TV returns")
    func foregroundReconnectContinuesUntilAvailable() async throws {
        let tv = try testTV(
            address: "192.168.10.20",
            reportedDeviceID: "synthetic-tv-a",
            model: "TEST_MODEL_A"
        )
        let clock = ManualRemoteSessionClock()
        let driver = MockRemoteSessionDriver(
            outcomes: [
                .success(tv: tv, announcesPairing: false),
                .failure(.offline),
                .failure(.offline),
                .success(tv: tv, announcesPairing: false),
            ],
            healthFailures: [.unavailable, .unavailable]
        )
        let session = makeTestSession(
            driver: driver,
            clock: clock,
            configuration: testConfiguration(
                reconnectDelays: [.seconds(2)],
                repeatsLastReconnectDelay: true,
                healthCheckInterval: .seconds(5),
                healthCheckTimeout: .seconds(9)
            )
        )

        await session.connect(to: tv.address.rawValue)
        try await resume(clock: clock, duration: .seconds(5))
        try await driver.changes.wait { await driver.healthCheckCallCount == 1 }
        try await resume(clock: clock, duration: .seconds(1))
        try await waitForState(session, .reconnecting(attempt: 1))

        try await resume(clock: clock, duration: .seconds(2))
        try await driver.changes.wait { await driver.connectCallCount == 2 }
        try await waitForState(session, .reconnecting(attempt: 2))

        try await resume(clock: clock, duration: .seconds(2))
        try await driver.changes.wait { await driver.connectCallCount == 3 }
        try await waitForState(session, .reconnecting(attempt: 3))

        try await resume(clock: clock, duration: .seconds(2))
        try await driver.changes.wait { await driver.connectCallCount == 4 }

        try await waitForState(session, .connected(tv))
        #expect(await session.state == .connected(tv))
        await session.disconnect()
    }

    @Test("Background pauses retry and foreground reconnects immediately")
    func reconnectIsForegroundOnly() async throws {
        let tv = try testTV(
            address: "192.168.10.20", reportedDeviceID: "synthetic-tv-a", model: "TEST_MODEL_A")
        let clock = ManualRemoteSessionClock()
        let driver = MockRemoteSessionDriver(
            outcomes: [
                .failure(.offline),
                .success(tv: tv, announcesPairing: false),
            ]
        )
        let session = makeTestSession(
            driver: driver,
            clock: clock,
            configuration: testConfiguration(reconnectDelays: [.seconds(30)])
        )

        await session.connect(to: tv.address.rawValue)
        await session.applicationDidEnterBackground()

        #expect(await session.state == .offline)
        #expect(await driver.connectCallCount == 1)
        try await clock.changes.wait { await clock.pendingSleeps.isEmpty }

        await session.applicationWillEnterForeground()

        try await waitForState(session, .connected(tv))
        #expect(await driver.connectCallCount == 2)
    }

    /// Proves repeated background returns reconnect without overlapping driver sessions.
    @Test("Ten background returns reconnect without overlapping sessions")
    func repeatedBackgroundReturnsStayConnected() async throws {
        let tv = try testTV(
            address: "192.168.10.20",
            reportedDeviceID: "synthetic-tv-a",
            model: "TEST_MODEL_A"
        )
        let driver = MockRemoteSessionDriver(
            outcomes: Array(
                repeating: .success(tv: tv, announcesPairing: false),
                count: 11
            )
        )
        let session = makeTestSession(
            driver: driver,
            configuration: testConfiguration(reconnectDelays: [.seconds(2)])
        )

        await session.connect(to: tv.address.rawValue)
        for _ in 0..<10 {
            await session.applicationDidEnterBackground()
            #expect(await session.state == .offline)
            await session.applicationWillEnterForeground()
            try await waitForState(session, .connected(tv))
        }

        #expect(await driver.connectCallCount == 11)
        #expect(await driver.activeSessionDisconnectCallCount == 10)
        #expect(await driver.maximumActiveConnectionCount == 1)
        await session.disconnect()
    }

    /// Proves foreground recovery is visible before serialized driver teardown completes.
    @Test("Foreground recovery is visible while background teardown finishes")
    func foregroundRecoveryDoesNotWaitBehindBackgroundTeardown() async throws {
        let tv = try testTV(
            address: "192.168.10.20",
            reportedDeviceID: "synthetic-tv-a",
            model: "TEST_MODEL_A"
        )
        let clock = ManualRemoteSessionClock()
        let driver = ControlledPairingRemovalDriver(tv: tv)
        let session = makeTestSession(
            driver: driver,
            clock: clock,
            configuration: testConfiguration(
                disconnectTimeout: .seconds(4),
                reconnectDelays: [.seconds(30)]
            )
        )

        await session.connect(to: tv.address.rawValue)
        var disconnectStarts = driver.disconnectStarts.makeAsyncIterator()

        await session.applicationDidEnterBackground()
        try #require(await disconnectStarts.next() != nil)

        #expect(await session.state == .offline)
        #expect(await driver.callLog == ["connect", "disconnect-start"])

        await session.applicationWillEnterForeground()
        try await waitForState(session, .reconnecting(attempt: 1))

        #expect(await driver.callLog == ["connect", "disconnect-start"])
        await driver.completeDisconnect()

        try await waitForState(session, .connected(tv))
        #expect(
            await driver.callLog == [
                "connect", "disconnect-start", "disconnect-finish", "connect",
            ]
        )
        await session.disconnect()
    }

    /// Proves a second background event cancels recovery before a new connection starts.
    @Test("Foreground recovery stops when the app backgrounds again")
    func foregroundRecoveryStopsAfterAnotherBackgroundEvent() async throws {
        let tv = try testTV(
            address: "192.168.10.20",
            reportedDeviceID: "synthetic-tv-a",
            model: "TEST_MODEL_A"
        )
        let driver = ControlledPairingRemovalDriver(tv: tv)
        let session = makeTestSession(
            driver: driver,
            configuration: testConfiguration(reconnectDelays: [.seconds(30)])
        )

        await session.connect(to: tv.address.rawValue)
        var disconnectStarts = driver.disconnectStarts.makeAsyncIterator()

        await session.applicationDidEnterBackground()
        try #require(await disconnectStarts.next() != nil)

        await session.applicationWillEnterForeground()
        try await waitForState(session, .reconnecting(attempt: 1))

        await session.applicationDidEnterBackground()
        #expect(await session.state == .offline)
        let disconnectInvocations = await driver.disconnectInvocationCount

        await driver.completeDisconnect()
        try await driver.changes.wait { await driver.disconnectInvocationCount == disconnectInvocations + 1 }
        try await driver.changes.wait { await driver.callLog.last == "disconnect-finish" }

        #expect(await session.state == .offline)
        #expect(await driver.callLog == ["connect", "disconnect-start", "disconnect-finish"])
        await session.disconnect()
    }

    @MainActor
    @Test(
        "The Home scene consumer cancels a parked foreground handshake before delivering the next active edge"
    )
    func sceneConsumerCancelsForegroundHandshake() async throws {
        let original = try documentationTV(address: "192.0.2.49", reportedDeviceID: "synthetic-lifecycle-tv")
        let stale = try documentationTV(address: "192.0.2.50", reportedDeviceID: original.reportedDeviceID)
        let driver = LifecycleHandshakeFixture(current: original, stale: stale)
        let controller = makeTestSession(
            driver: driver, configuration: testConfiguration(reconnectDelays: []))
        let store = RemoteSessionStore(controller: controller)
        await store.connect(to: original.connectionTarget)

        let updates = await controller.states()
        let observed = Task {
            var states: [RemoteSessionState] = []
            for await state in updates {
                states.append(state)
                if state == .idle { break }
            }
            return states
        }
        trackTestTask(observed)
        let events = ScenePhaseEvents()
        let consumer = Task { await events.consume(session: store, onBackground: {}) }
        trackTestTask(consumer)
        defer { consumer.cancel() }
        events.continuation.yield(.background)
        try await waitForState(controller, .offline)
        events.continuation.yield(.active)
        try await driver.changes.wait { await driver.isParked }

        events.continuation.yield(.background)
        try await driver.changes.wait { await driver.cancelledParkedHandshake }
        try await waitForState(controller, .offline)
        #expect(await driver.isParked)
        events.continuation.yield(.active)
        try await driver.changes.wait { await driver.connectionCount == 3 }
        try await waitForState(controller, .connected(original))

        await driver.finishParkedHandshake()
        try await driver.changes.wait { await driver.didFinishParkedHandshake }
        try await waitForObservedState { store.connectedTV == original }
        #expect(await controller.state == .connected(original))
        await controller.disconnect()
        let states = await observed.value
        #expect(
            states == [
                .connected(original), .offline, .reconnecting(attempt: 1), .offline,
                .reconnecting(attempt: 1), .connected(original), .idle,
            ])
        #expect(!states.contains(.connected(stale)))
    }

    @Test("A meaningful network recovery bypasses the pending delay")
    func networkRecoveryRetriesImmediately() async throws {
        let tv = try testTV(
            address: "192.168.10.20", reportedDeviceID: "synthetic-tv-a", model: "TEST_MODEL_A")
        let clock = ManualRemoteSessionClock()
        let driver = MockRemoteSessionDriver(
            outcomes: [
                .failure(.offline),
                .success(tv: tv, announcesPairing: false),
            ]
        )
        let session = makeTestSession(
            driver: driver,
            clock: clock,
            configuration: testConfiguration(reconnectDelays: [.seconds(30)])
        )

        await session.networkReachabilityChanged(isReachable: true)
        await session.connect(to: tv.address.rawValue)
        try await clock.changes.wait { await clock.pendingSleeps.contains(.seconds(30)) }

        await session.networkReachabilityChanged(isReachable: false)
        await session.networkReachabilityChanged(isReachable: true)

        #expect(await session.state == .connected(tv))
        #expect(await driver.connectCallCount == 2)
        try await clock.changes.wait { await clock.pendingSleeps.isEmpty }
    }

    @Test("Wi-Fi path hints do not restart an active handshake or pairing", arguments: [false, true])
    func pathHintsPreserveConnectionAttempt(_ pairing: Bool) async throws {
        let driver = SuspendedRemoteSessionDriver(announcesPairing: pairing)
        let controller = makeTestSession(driver: driver)
        var starts = driver.connectionStarts.makeAsyncIterator()
        let target = TVConnectionTarget(
            brand: .samsung, reportedDeviceID: "synthetic-path-hint-tv",
            address: try PrivateIPv4Address(documentationAddressForTesting: "192.0.2.40"),
            controlPort: 8002)
        let attempt = Task { await controller.connect(to: target) }
        trackTestTask(attempt)
        try #require(await starts.next() != nil)
        await controller.networkReachabilityChanged(isReachable: false)
        await controller.networkReachabilityChanged(isReachable: true)
        #expect(await driver.connectionStartCount == 1)
        #expect(await driver.cancelledConnectionCount == 0)
        #expect(await controller.state == (pairing ? .pairing : .connecting))
        await controller.disconnect()
        await attempt.value
        #expect(await driver.cancelledConnectionCount == 1)
    }

    @Test("A held handshake failure uses the latest Wi-Fi hint for retry", arguments: [false, true])
    func handshakeFailureRespectsLatestPath(_ restored: Bool) async throws {
        let driver = SuspendedRemoteSessionDriver()
        let clock = ManualRemoteSessionClock()
        let controller = makeTestSession(
            driver: driver, clock: clock,
            configuration: testConfiguration(reconnectDelays: [.seconds(30)]))
        let target = TVConnectionTarget(
            brand: .samsung, reportedDeviceID: "synthetic-latest-path-tv",
            address: try PrivateIPv4Address(documentationAddressForTesting: "198.51.100.40"),
            controlPort: 8002)
        var starts = driver.connectionStarts.makeAsyncIterator()
        let attempt = Task { await controller.connect(to: target) }
        trackTestTask(attempt)
        try #require(await starts.next() != nil)
        await controller.networkReachabilityChanged(isReachable: false)
        if restored { await controller.networkReachabilityChanged(isReachable: true) }
        await driver.failPendingConnection()
        await attempt.value
        #expect(await controller.state == (restored ? .reconnecting(attempt: 1) : .offline))
        if restored {
            try await resume(clock: clock, duration: .seconds(30))
            try await driver.changes.wait { await driver.connectionStartCount == 2 }
        } else {
            #expect(await driver.connectionStartCount == 1)
        }
        await controller.disconnect()
    }

    @Test("A brief Wi-Fi path flap does not tear down a connected TV")
    func briefNetworkLossKeepsSessionConnected() async throws {
        let tv = try testTV(
            address: "192.168.10.20", reportedDeviceID: "synthetic-tv-a", model: "TEST_MODEL_A")
        let clock = ManualRemoteSessionClock()
        let driver = MockRemoteSessionDriver(
            outcomes: [.success(tv: tv, announcesPairing: false)]
        )
        let session = makeTestSession(
            driver: driver,
            clock: clock,
            configuration: testConfiguration(reconnectDelays: [.seconds(30)])
        )

        await session.networkReachabilityChanged(isReachable: true)
        await session.connect(to: tv.address.rawValue)
        await session.networkReachabilityChanged(isReachable: false)
        #expect(await session.state == .connected(tv))
        try await clock.changes.wait { await clock.pendingSleeps.contains(.seconds(1)) }

        await session.networkReachabilityChanged(isReachable: true)

        #expect(await session.state == .connected(tv))
        #expect(await driver.connectCallCount == 1)
        #expect(await driver.activeSessionDisconnectCallCount == 0)
        #expect(await clock.pendingSleeps.isEmpty)
        await session.disconnect()
    }

    @Test("Sustained Wi-Fi loss confirms the TV is offline")
    func sustainedNetworkLossDisconnectsSession() async throws {
        let tv = try testTV(
            address: "192.168.10.20", reportedDeviceID: "synthetic-tv-a", model: "TEST_MODEL_A")
        let clock = ManualRemoteSessionClock()
        let driver = MockRemoteSessionDriver(
            outcomes: [.success(tv: tv, announcesPairing: false)]
        )
        let session = makeTestSession(
            driver: driver,
            clock: clock,
            configuration: testConfiguration(reconnectDelays: [.seconds(30)])
        )

        await session.networkReachabilityChanged(isReachable: true)
        await session.connect(to: tv.address.rawValue)
        await session.networkReachabilityChanged(isReachable: false)
        try await resume(clock: clock, duration: .seconds(1))
        try await waitForState(session, .offline)
        try await driver.changes.wait { await driver.activeSessionDisconnectCallCount == 1 }

        #expect(await driver.activeSessionDisconnectCallCount == 1)
        #expect(await driver.connectCallCount == 1)
    }

    @Test("Switching TVs cancels the old attempt before starting the new one")
    func rapidTVSwitchKeepsOneSession() async throws {
        let firstAddress = try PrivateIPv4Address("192.168.10.20")
        let secondTV = try testTV(
            address: "192.168.10.21", reportedDeviceID: "synthetic-tv-b", model: "TEST_MODEL_B")
        let driver = SwitchingRemoteSessionDriver(
            suspendedAddress: firstAddress,
            successfulTV: secondTV
        )
        let session = makeTestSession(driver: driver)

        let firstConnection = Task {
            await session.connect(to: firstAddress.rawValue)
        }
        trackTestTask(firstConnection)
        var starts = driver.connectionStarts.makeAsyncIterator()
        try #require(await starts.next() != nil)

        let secondConnection = Task {
            await session.connect(to: secondTV.address.rawValue)
        }
        trackTestTask(secondConnection)
        await firstConnection.value
        await secondConnection.value

        #expect(await session.state == .connected(secondTV))
        #expect(await driver.cancelledConnectionCount == 1)
        #expect(await driver.maximumActiveConnectionCount == 1)
    }

    @Test("Reconnect followed by disconnect tears down the latest driver session")
    func reconnectThenDisconnectRunsFreshTeardown() async throws {
        let firstTV = try testTV(
            address: "192.168.10.20", reportedDeviceID: "synthetic-tv-a", model: "TEST_MODEL_A")
        let secondTV = try testTV(
            address: "192.168.10.21", reportedDeviceID: "synthetic-tv-b", model: "TEST_MODEL_B")
        let driver = MockRemoteSessionDriver(
            outcomes: [
                .success(tv: firstTV, announcesPairing: false),
                .success(tv: secondTV, announcesPairing: false),
            ]
        )
        let session = makeTestSession(driver: driver)

        await session.connect(to: firstTV.address.rawValue)
        await session.connect(to: secondTV.address.rawValue)
        await session.disconnect()

        #expect(await session.state == .idle)
        #expect(await driver.activeConnectionCount == 0)
        #expect(await driver.maximumActiveConnectionCount == 1)
    }

    @Test("Connection timeout cancels the driver and reports the timed out operation")
    func connectionTimeoutIsEnforced() async throws {
        let clock = ManualRemoteSessionClock()
        let driver = SuspendedRemoteSessionDriver()
        let session = makeTestSession(
            driver: driver,
            clock: clock,
            configuration: testConfiguration(
                connectionTimeout: .seconds(5),
                reconnectDelays: []
            )
        )

        let connection = Task {
            await session.connect(to: "192.168.10.20")
        }
        trackTestTask(connection)
        var starts = driver.connectionStarts.makeAsyncIterator()
        try #require(await starts.next() != nil)
        try await resume(clock: clock, duration: .seconds(5))
        await connection.value

        #expect(await session.state == .failed(.timedOut(.connect)))
        #expect(await driver.cancelledConnectionCount == 1)
    }

    @Test("The longer pairing deadline starts only after the TV requests approval")
    func pairingExtendsConnectionDeadline() async throws {
        let clock = ManualRemoteSessionClock()
        let driver = SuspendedRemoteSessionDriver(announcesPairing: true)
        let session = makeTestSession(
            driver: driver,
            clock: clock,
            configuration: testConfiguration(
                connectionTimeout: .seconds(5),
                pairingTimeout: .seconds(20),
                reconnectDelays: []
            )
        )

        let connection = Task {
            await session.connect(to: "192.168.10.20")
        }
        trackTestTask(connection)
        var starts = driver.connectionStarts.makeAsyncIterator()
        try #require(await starts.next() != nil)
        try await waitForState(session, .pairing)
        try await clock.changes.wait {
            let pendingSleeps = await clock.pendingSleeps
            return pendingSleeps.contains(.seconds(20)) && !pendingSleeps.contains(.seconds(5))
        }

        try await resume(clock: clock, duration: .seconds(20))
        await connection.value

        #expect(await session.state == .failed(.timedOut(.connect)))
        #expect(await driver.cancelledConnectionCount == 1)
    }

    @Test("Cancelling the caller cancels the in-flight connection")
    func callerCancellationStopsConnection() async throws {
        let driver = SuspendedRemoteSessionDriver()
        let session = makeTestSession(driver: driver)
        let connection = Task {
            await session.connect(to: "192.168.10.20")
        }
        trackTestTask(connection)
        var starts = driver.connectionStarts.makeAsyncIterator()
        try #require(await starts.next() != nil)

        connection.cancel()
        await connection.value

        #expect(await session.state == .offline)
        #expect(await driver.cancelledConnectionCount == 1)
    }

    @Test("Dismissing setup cancels its connection before disconnecting the session")
    func setupDismissalCannotRestoreASuspendedConnection() async throws {
        let driver = SuspendedRemoteSessionDriver()
        let session = makeTestSession(driver: driver)
        let connection = Task {
            await session.connect(to: "192.168.10.20")
        }
        trackTestTask(connection)
        var starts = driver.connectionStarts.makeAsyncIterator()
        try #require(await starts.next() != nil)

        connection.cancel()
        await session.disconnect()
        await connection.value

        #expect(await session.state == .idle)
        #expect(await driver.cancelledConnectionCount == 1)
    }

    @Test("Replacing then dismissing setup cannot leave the newer connection running")
    func replacementTaskCleanupRemainsOwnershipSpecific() async throws {
        let driver = SuspendedRemoteSessionDriver()
        let session = makeTestSession(driver: driver)
        var starts = driver.connectionStarts.makeAsyncIterator()

        let first = Task { await session.connect(to: "192.168.10.20") }
        trackTestTask(first)
        try #require(await starts.next() != nil)
        first.cancel()

        let second = Task { await session.connect(to: "192.168.10.21") }
        trackTestTask(second)
        try #require(await starts.next() != nil)
        await first.value
        second.cancel()
        await session.disconnect()
        await second.value

        #expect(await session.state == .idle)
        #expect(await driver.cancelledConnectionCount == 2)
    }

    @Test("Command timeout cancels the write and keeps the failure explicit")
    func commandTimeoutIsEnforced() async throws {
        let tv = try testTV(
            address: "192.168.10.20", reportedDeviceID: "synthetic-tv-a", model: "TEST_MODEL_A")
        let clock = ManualRemoteSessionClock()
        let driver = SuspendedCommandRemoteSessionDriver(tv: tv)
        let session = makeTestSession(
            driver: driver,
            clock: clock,
            configuration: testConfiguration(
                commandTimeout: .seconds(3),
                reconnectDelays: []
            )
        )
        await session.connect(to: tv.address.rawValue)

        let command = Task {
            try await session.send(.select)
        }
        trackTestTask(command)
        var starts = driver.commandStarts.makeAsyncIterator()
        try #require(await starts.next() != nil)
        try await resume(clock: clock, duration: .seconds(3))

        await #expect(throws: RemoteSessionControllerError.timedOut(.send)) {
            try await command.value
        }
        #expect(await session.state == .failed(.timedOut(.send)))
        try await driver.changes.wait { await driver.cancelledCommandCount == 1 }
        #expect(await driver.cancelledCommandCount == 1)
    }

    @Test("Cancelling the caller cancels an in-flight command without losing the session")
    func callerCancellationStopsCommand() async throws {
        let tv = try testTV(
            address: "192.168.10.20", reportedDeviceID: "synthetic-tv-a", model: "TEST_MODEL_A")
        let driver = SuspendedCommandRemoteSessionDriver(tv: tv)
        let session = makeTestSession(driver: driver)
        await session.connect(to: tv.address.rawValue)
        let command = Task {
            try await session.send(.select)
        }
        trackTestTask(command)
        var starts = driver.commandStarts.makeAsyncIterator()
        try #require(await starts.next() != nil)

        command.cancel()

        await #expect(throws: CancellationError.self) {
            try await command.value
        }
        #expect(await session.state == .connected(tv))
        try await driver.changes.wait { await driver.cancelledCommandCount == 1 }
        #expect(await driver.cancelledCommandCount == 1)
    }

    @Test("Concurrent command submissions reach the driver in FIFO order")
    func commandSubmissionsAreSerialized() async throws {
        let tv = try testTV(
            address: "192.168.10.20", reportedDeviceID: "synthetic-tv-a", model: "TEST_MODEL_A")
        let driver = SuspendedCommandRemoteSessionDriver(tv: tv)
        let session = makeTestSession(driver: driver)
        await session.connect(to: tv.address.rawValue)
        var starts = driver.commandStarts.makeAsyncIterator()

        let first = Task { try await session.send(.up) }
        trackTestTask(first)
        try #require(await starts.next() != nil)
        let second = Task { try await session.send(.down) }
        trackTestTask(second)

        await driver.completeCommand()
        try await first.value
        try #require(await starts.next() != nil)
        #expect(await driver.receivedCommands == [.up, .down])
        await driver.completeCommand()
        try await second.value
    }

    @Test(
        "A parked write allows one pending repeat and release or expiry makes Select next",
        arguments: [true, false])
    func releasedOrExpiredHoldDropsQueuedRepeat(release: Bool) async throws {
        let tv = try documentationTV(address: "192.0.2.81", reportedDeviceID: "synthetic-hold-tv")
        let driver = SuspendedCommandRemoteSessionDriver(tv: tv)
        let now = ManualInputTime()
        let session = makeTestSession(
            driver: driver, initialState: .connected(tv), commandNow: { now.read() })
        let scope = try #require(session.writeScope)
        let hold = RemoteInputLifetime()
        var starts = driver.commandStarts.makeAsyncIterator()

        #expect(session.submitInput(.down, scope: scope))
        try #require(await starts.next() != nil)
        let admittedTicks = (0..<25).filter { _ in session.submitInput(.down, scope: scope, lifetime: hold) }
        #expect(admittedTicks.count == 1)

        if release {
            hold.release()
            #expect(!session.submitInput(.down, scope: scope, lifetime: hold))
        } else {
            now.advance(by: .milliseconds(251))
        }
        #expect(session.submitInput(.select, scope: scope))
        await driver.completeCommand()
        try #require(await starts.next() != nil)
        #expect(await driver.receivedCommands == [.down, .select])
        await driver.completeCommand()
        await session.disconnect()
    }

    @Test("Stopping a swipe drops distinct queued steps and lets its started write finish")
    func stoppedSwipeDropsQueuedSteps() async throws {
        let tv = try documentationTV(address: "192.0.2.81", reportedDeviceID: "synthetic-swipe-tv")
        let driver = SuspendedCommandRemoteSessionDriver(tv: tv)
        let now = ManualInputTime()
        let session = makeTestSession(
            driver: driver, initialState: .connected(tv), commandNow: { now.read() })
        let scope = try #require(session.writeScope)
        let swipe = RemoteInputLifetime(coalescesRepeats: false)
        var starts = driver.commandStarts.makeAsyncIterator()

        #expect(session.submitInput(.right, scope: scope, lifetime: swipe))
        try #require(await starts.next() != nil)
        #expect(session.submitInput(.down, scope: scope, lifetime: swipe))
        #expect(session.submitInput(.left, scope: scope, lifetime: swipe))
        #expect(session.waitingWriteCount == 2)
        swipe.release()
        #expect(!session.submitInput(.up, scope: scope, lifetime: swipe))
        #expect(session.submitInput(.select, scope: scope))
        #expect(await driver.receivedCommands == [.right])
        await driver.completeCommand()
        try #require(await starts.next() != nil)
        #expect(await driver.receivedCommands == [.right, .select])
        #expect(await driver.cancelledCommandCount == 0)
        await driver.completeCommand()
        await session.disconnect()
    }

    @Test("A delayed first preflight cannot let a ready second input overtake it")
    func inputOrderSurvivesUnevenPreflight() async throws {
        let tv = try documentationTV(address: "192.0.2.82", reportedDeviceID: "synthetic-order-tv")
        let driver = OrderedCommandFixture()
        let now = ManualInputTime()
        let session = makeTestSession(
            driver: driver, initialState: .connected(tv), commandNow: { now.read() })
        let scope = try #require(session.writeScope)

        #expect(session.submitInput(.up, scope: scope))
        try await driver.changes.wait { await driver.hasParkedPreflight }
        #expect(session.submitInput(.select, scope: scope))
        #expect(session.waitingWriteCount == 1)
        #expect(await driver.preflightCount == 1)
        #expect(await driver.commands.isEmpty)
        await driver.releasePreflight()

        try await driver.changes.wait { await driver.commands.count == 2 }
        #expect(await driver.commands == [.up, .select])
        #expect(await session.state == .connected(tv))
        await session.disconnect()
    }

    @Test("An expired tap is dropped before the write and leaves the healthy session usable")
    func expiredTapDoesNotTearDownSession() async throws {
        let tv = try documentationTV(address: "192.0.2.83", reportedDeviceID: "synthetic-expiry-tv")
        let driver = SuspendedCommandRemoteSessionDriver(tv: tv)
        let now = ManualInputTime()
        let session = makeTestSession(
            driver: driver, initialState: .connected(tv), commandNow: { now.read() })
        let scope = try #require(session.writeScope)
        var starts = driver.commandStarts.makeAsyncIterator()
        let (outcomes, continuation) = AsyncStream<Bool>.makeStream()
        var results = outcomes.makeAsyncIterator()

        #expect(session.submitInput(.up, scope: scope))
        try #require(await starts.next() != nil)
        #expect(
            session.submitInput(.down, scope: scope) { result in
                if case .failure(let error) = result {
                    continuation.yield(error is CancellationError)
                } else {
                    continuation.yield(false)
                }
            })
        now.advance(by: .seconds(4))
        #expect(session.submitInput(.select, scope: scope))
        await driver.completeCommand()

        let wasCancelled = await results.next()
        try #require(wasCancelled != nil)
        #expect(wasCancelled == true)
        try #require(await starts.next() != nil)
        #expect(await driver.receivedCommands == [.up, .select])
        #expect(await session.state == .connected(tv))
        await driver.completeCommand()
        await session.disconnect()
    }

    @Test(
        "The initial timer can only drop a waiter, even after a write claims the handoff",
        arguments: [false, true])
    func preWriteDeadlineHandoff(writeBeginsFirst: Bool) async throws {
        let clock = ManualRemoteSessionClock()
        let execution = RemoteSessionCommandExecution()
        let begin = RemoteSessionTimeoutRace<Void>()
        let arm = RemoteSessionTimeoutRace<Void>()
        let finish = RemoteSessionTimeoutRace<Void>()
        DeterministicTestResources.onCancel {
            begin.resolve(.failure(CancellationError()))
            arm.resolve(.failure(CancellationError()))
            finish.resolve(.failure(CancellationError()))
        }
        let (began, didBegin) = AsyncStream<Void>.makeStream()
        let (expired, didExpire) = AsyncStream<Bool>.makeStream()
        let work = Task {
            try await RemoteSessionTimeout.runWithExtendableDeadline(
                operation: .send, initialTimeout: .milliseconds(250), clock: clock,
                expireBeforeWriting: {
                    let dropped = execution.expireBeforeWriting()
                    didExpire.yield(dropped)
                    return dropped
                }
            ) { armWriteDeadline in
                try await withCheckedThrowingContinuation { begin.install($0) }
                try execution.begin(invalidatesConnection: false)
                didBegin.yield()
                try await withCheckedThrowingContinuation { arm.install($0) }
                armWriteDeadline(.seconds(2))
                try await withCheckedThrowingContinuation { finish.install($0) }
            }
        }
        trackTestTask(work)

        if writeBeginsFirst {
            begin.resolve(.success(()))
            var iterator = began.makeAsyncIterator()
            try #require(await iterator.next() != nil)
        }
        try await resume(clock: clock, duration: .milliseconds(250))
        var expiries = expired.makeAsyncIterator()
        let didDrop = await expiries.next()
        try #require(didDrop != nil)
        #expect(didDrop == !writeBeginsFirst)

        if writeBeginsFirst {
            arm.resolve(.success(()))
            try await clock.changes.wait { await clock.pendingSleeps.contains(.seconds(2)) }
            finish.resolve(.success(()))
            // The stale timer already ran in the gap between beginning and arming.
            // It must leave the operation free to finish successfully.
            try await work.value
        } else {
            await #expect(throws: RemoteSessionPreWriteDrop.self) { try await work.value }
            begin.resolve(.success(()))
            #expect(throws: RemoteSessionPreWriteDrop.self) {
                try execution.begin(invalidatesConnection: false)
            }
        }
    }

    @Test("A repeat parked in preflight has only the age left when it reached the front of the FIFO")
    func queuedRepeatExpiresDuringPreflight() async throws {
        let tv = try documentationTV(address: "192.0.2.86", reportedDeviceID: "synthetic-preflight-tv")
        let clock = ManualRemoteSessionClock()
        let now = ManualInputTime()
        let driver = OrderedCommandFixture(parkedPreflights: [1, 2])
        let session = makeTestSession(
            driver: driver, clock: clock, initialState: .connected(tv), commandNow: { now.read() })
        let scope = try #require(session.writeScope)
        let hold = RemoteInputLifetime()
        let (outcomes, completion) = AsyncStream<Bool>.makeStream()

        #expect(session.submitInput(.up, scope: scope))
        try await driver.changes.wait { await driver.hasParkedPreflight }
        #expect(
            session.submitInput(.down, scope: scope, lifetime: hold) {
                if case .failure(let error) = $0 {
                    completion.yield(error is CancellationError)
                } else {
                    completion.yield(false)
                }
            })
        now.advance(by: .milliseconds(175))
        await driver.releasePreflight()
        try await driver.changes.wait {
            await driver.isPreflightParked(number: 2)
        }
        try await resume(clock: clock, duration: .milliseconds(75))
        var results = outcomes.makeAsyncIterator()
        let wasCancelled = await results.next()
        try #require(wasCancelled != nil)
        #expect(wasCancelled == true)
        #expect(await session.state == .connected(tv))
        #expect(await driver.disconnectCount == 0)

        await driver.releasePreflight()
        #expect(session.submitInput(.select, scope: scope))
        try await driver.changes.wait { await driver.commands.count == 2 }
        #expect(await driver.commands == [.up, .select])
        await session.disconnect()
    }

    enum WriteScopeChange: CaseIterable, Sendable {
        case background, disconnect, reconnect, switchTV
    }

    @Test(
        "Lifecycle changes cancel queued input and reject the previously presented scope",
        arguments: WriteScopeChange.allCases)
    func lifecycleInvalidatesSubmittedInput(change: WriteScopeChange) async throws {
        let original = try documentationTV(address: "192.0.2.87", reportedDeviceID: "synthetic-original-tv")
        let replacement = try documentationTV(
            address: "192.0.2.88", reportedDeviceID: "synthetic-replacement-tv")
        let driver = SuspendedCommandRemoteSessionDriver(tv: original, replacement: replacement)
        let now = ManualInputTime()
        let session = makeTestSession(driver: driver, commandNow: { now.read() })
        await session.connect(to: original.connectionTarget)
        let staleScope = try #require(session.writeScope)
        var starts = driver.commandStarts.makeAsyncIterator()
        let cancelled = RemoteSessionTimeoutRace<Void>()
        DeterministicTestResources.onCancel { cancelled.resolve(.failure(CancellationError())) }
        #expect(session.submitInput(.up, scope: staleScope))
        try #require(await starts.next() != nil)
        #expect(session.submitInput(.down, scope: staleScope) { cancelled.resolve($0) })
        #expect(session.waitingWriteCount == 1)

        switch change {
        case .background:
            await session.applicationDidEnterBackground()
            #expect(session.writeScope == nil)
            #expect(!session.submitInput(.left, scope: staleScope))
            await session.applicationWillEnterForeground()
            try await waitForWriteScope(session)
        case .disconnect:
            await session.disconnect()
            #expect(session.writeScope == nil)
            #expect(!session.submitInput(.left, scope: staleScope))
            await session.connect(to: original.connectionTarget)
        case .reconnect:
            await session.connect(to: original.connectionTarget)
        case .switchTV:
            await session.connect(to: replacement.connectionTarget)
        }
        await #expect(throws: CancellationError.self) {
            try await withCheckedThrowingContinuation { cancelled.install($0) }
        }
        let freshScope = try #require(session.writeScope)
        #expect(freshScope.generation != staleScope.generation)
        #expect(freshScope.connectionID != staleScope.connectionID)
        #expect(freshScope.deviceKey == (change == .switchTV ? replacement : original).stableDeviceKey)
        #expect(!session.submitInput(.left, scope: staleScope))
        #expect(session.submitInput(.select, scope: freshScope))
        try #require(await starts.next() != nil)
        #expect(await driver.receivedCommands == [.up, .select])
        await driver.completeCommand()
        await session.disconnect()
    }

    @Test(
        "The catalog response can remain parked while navigation writes finish in order",
        arguments: [false, true])
    func parkedCatalogDoesNotBlockNavigation(launch: Bool) async throws {
        let tv = try documentationTV(address: "192.0.2.84", reportedDeviceID: "synthetic-catalog-tv")
        let clock = ManualRemoteSessionClock()
        let now = ManualInputTime()
        let driver = OrderedCommandFixture(parkedPreflights: [], clock: clock)
        let session = makeTestSession(
            driver: driver, clock: clock, initialState: .connected(tv), commandNow: { now.read() })
        let scope = try #require(session.writeScope)
        let app = try TVAppShortcut(
            name: "Synthetic", target: .samsung(appID: "synthetic-app", deepLink: false))
        let request = Task {
            try await session.convenience(
                launch ? .launch(app) : .apps, expectedDeviceKey: tv.stableDeviceKey)
        }
        trackTestTask(request)
        try await driver.changes.wait { await driver.catalogFrameSent }

        #expect(session.submitInput(.up, scope: scope))
        #expect(session.submitInput(.select, scope: scope))
        try await driver.changes.wait { await driver.commands.count == 2 }
        #expect(await driver.commands == [.up, .select])
        #expect(await session.state == .connected(tv))
        #expect(await driver.disconnectCount == 0)

        await driver.catalog.receive(.success([app]))
        let result = try await request.value
        #expect(result == (launch ? .sent : .apps([app])))
        await session.disconnect()
    }

    enum CatalogWriteOutcome: CaseIterable, Sendable {
        case timeout, cancelThenTimeout, cancelThenFinish
    }

    enum SamsungWriteKind: String, CaseIterable, Sendable {
        case launch = "ed.apps.launch"
        case command = "KEY_UP"
        case text = "SendInputString"
    }

    @Test(
        "Cancelling a caller keeps each started Samsung write owned through completion or recovery",
        arguments: SamsungWriteKind.allCases, [false, true])
    func cancelledSamsungWrite(kind: SamsungWriteKind, stalls: Bool) async throws {
        let tv = try documentationTV(address: "192.0.2.89", reportedDeviceID: "synthetic-samsung-write")
        let app = try TVAppShortcut(
            name: "Synthetic", target: .samsung(appID: "synthetic-app", deepLink: false))
        let clock = ManualRemoteSessionClock()
        let driver = SamsungSocketSessionFixture(
            tv: tv, parkedFrame: kind.rawValue, clock: clock, availableApp: app)
        let session = makeTestSession(
            driver: driver, clock: clock,
            configuration: testConfiguration(reconnectDelays: [.milliseconds(400)]))
        await session.connect(to: tv.connectionTarget)
        let originalScope = try #require(session.writeScope)
        let request = Task {
            switch kind {
            case .launch:
                _ = try await session.convenience(.launch(app), expectedDeviceKey: tv.stableDeviceKey)
            case .command: try await session.send(.up, expectedDeviceKey: tv.stableDeviceKey)
            case .text:
                try await session.sendText(
                    RemoteTextInput("Synthetic text"), expectedDeviceKey: tv.stableDeviceKey)
            }
        }
        trackTestTask(request)
        try await driver.socket.changes.wait { await driver.socket.hasParkedWrite }
        try await clock.changes.wait { await clock.pendingSleeps.contains(.seconds(2)) }
        request.cancel()

        if stalls {
            try await resume(clock: clock, duration: .seconds(2))
            try await waitForState(session, .reconnecting(attempt: 1))
            #expect(!session.submitInput(.left, scope: originalScope))
            try await resume(clock: clock, duration: .milliseconds(400))
            try await waitForWriteScope(session)
            #expect(session.writeScope?.connectionID != originalScope.connectionID)
            // The abandoned callback remains parked. It cannot hold either serializer.
            #expect(await driver.socket.hasParkedWrite)
            #expect(await driver.socket.frames == [kind.rawValue])
        } else {
            #expect(await session.state == .connected(tv))
            #expect(session.submitInput(.select, scope: originalScope))
            try #require(session.waitingWriteCount == 1)
            #expect(await driver.socket.frames == [kind.rawValue])
            await driver.socket.finishWrite()
            #expect(session.writeScope == originalScope)
        }

        let expectedFrames =
            kind == .text && !stalls
            ? [kind.rawValue, "SendInputEnd", "KEY_ENTER"] : [kind.rawValue, "KEY_ENTER"]
        if stalls { try await session.send(.select, expectedDeviceKey: tv.stableDeviceKey) }
        try await driver.socket.changes.wait { await driver.socket.frames == expectedFrames }
        #expect(await session.state == .connected(tv))
        await driver.socket.finishWrite()
        if stalls, kind != .launch {
            await #expect(throws: RemoteSessionControllerError.timedOut(.send)) { try await request.value }
        } else {
            await #expect(throws: CancellationError.self) { try await request.value }
        }
        await session.disconnect()
    }

    @Test("An expired convenience reports that it was never sent and leaves the session connected")
    func staleConvenienceReportsExpiry() async throws {
        let tv = try documentationTV(address: "192.0.2.89", reportedDeviceID: "synthetic-samsung-expiry")
        let app = try TVAppShortcut(
            name: "Synthetic", target: .samsung(appID: "synthetic-app", deepLink: false))
        let clock = ManualRemoteSessionClock()
        let driver = SamsungSocketSessionFixture(
            tv: tv, parkedFrame: "KEY_UP", clock: clock, availableApp: app)
        let now = ManualInputTime()
        let writeEnqueued = TestStateSignal()
        let session = makeTestSession(
            driver: driver, clock: clock, commandNow: { now.read() },
            onWriteEnqueued: { writeEnqueued.notify() })
        await session.connect(to: tv.connectionTarget)
        let scope = try #require(session.writeScope)
        #expect(session.submitInput(.up, scope: scope))
        try await driver.socket.changes.wait { await driver.socket.hasParkedWrite }
        let request = Task {
            try await session.convenience(.launch(app), expectedDeviceKey: tv.stableDeviceKey)
        }
        trackTestTask(request)
        try await writeEnqueued.wait { session.waitingWriteCount == 1 }
        now.advance(by: .milliseconds(3_100))
        await driver.socket.finishWrite()
        await #expect(throws: TVConvenienceError.requestExpired) { try await request.value }
        #expect(session.submitInput(.select, scope: scope))
        try await driver.socket.changes.wait { await driver.socket.frames == ["KEY_UP", "KEY_ENTER"] }
        #expect(await session.state == .connected(tv))
        await session.disconnect()
    }

    @Test(
        "A dropped Samsung catalog frame allows another Apps query on the same socket",
        arguments: [false, true], [false, true])
    func unsentSamsungCatalogCanRetry(cancel: Bool, launch: Bool) async throws {
        let tv = try documentationTV(address: "192.0.2.89", reportedDeviceID: "synthetic-samsung-retry")
        let app = try TVAppShortcut(
            name: "Synthetic", target: .samsung(appID: "synthetic-app", deepLink: false))
        let clock = ManualRemoteSessionClock()
        let driver = SamsungSocketSessionFixture(
            tv: tv, parkedFrame: "KEY_UP", clock: clock, catalogReply: app)
        let now = ManualInputTime()
        let writeEnqueued = TestStateSignal()
        let session = makeTestSession(
            driver: driver, clock: clock, commandNow: { now.read() },
            onWriteEnqueued: { writeEnqueued.notify() })
        await session.connect(to: tv.connectionTarget)
        let scope = try #require(session.writeScope)
        #expect(session.submitInput(.up, scope: scope))
        try await driver.socket.changes.wait { await driver.socket.hasParkedWrite }

        let request = Task {
            try await session.convenience(
                launch ? .launch(app) : .apps, expectedDeviceKey: tv.stableDeviceKey)
        }
        trackTestTask(request)
        try await writeEnqueued.wait { session.waitingWriteCount == 1 }
        if cancel {
            request.cancel()
            await #expect(throws: CancellationError.self) { try await request.value }
            await driver.socket.finishWrite()
        } else {
            now.advance(by: .milliseconds(3_100))
            await driver.socket.finishWrite()
            await #expect(throws: TVConvenienceError.requestExpired) { try await request.value }
        }
        #expect(await driver.socket.frames == ["KEY_UP"])
        let response = try await session.convenience(.apps, expectedDeviceKey: tv.stableDeviceKey)
        #expect(response == .apps([app]))
        #expect(await driver.socket.frames == ["KEY_UP", "ed.installedApp.get"])
        #expect(session.writeScope == scope)
        await session.disconnect()
    }

    @Test(
        "Samsung catalog frames keep a bounded write after the reader is cancelled",
        arguments: CatalogWriteOutcome.allCases)
    func stalledSamsungCatalogFrame(outcome: CatalogWriteOutcome) async throws {
        let tv = try documentationTV(address: "192.0.2.89", reportedDeviceID: "synthetic-samsung-apps")
        let clock = ManualRemoteSessionClock()
        let driver = SamsungSocketSessionFixture(tv: tv, parkedFrame: "ed.installedApp.get", clock: clock)
        let writeEnqueued = TestStateSignal()
        let session = makeTestSession(
            driver: driver, clock: clock,
            configuration: testConfiguration(reconnectDelays: [.milliseconds(400)]),
            onWriteEnqueued: { writeEnqueued.notify() })
        await session.connect(to: tv.connectionTarget)
        let originalScope = try #require(session.writeScope)
        let request = Task { try await session.convenience(.apps, expectedDeviceKey: tv.stableDeviceKey) }
        trackTestTask(request)
        try await driver.socket.changes.wait { await driver.socket.hasParkedWrite }
        try await clock.changes.wait { await clock.pendingSleeps.contains(.seconds(2)) }
        #expect(!(await clock.pendingSleeps.contains(.seconds(10))))

        if outcome != .timeout {
            request.cancel()
            await #expect(throws: CancellationError.self) { try await request.value }
            #expect(await session.state == .connected(tv))
            #expect(await driver.socket.hasParkedWrite)
        }
        if outcome == .cancelThenFinish {
            await #expect(throws: TVConvenienceError.unavailable) {
                try await session.convenience(.apps, expectedDeviceKey: tv.stableDeviceKey)
            }
            let nextKey = Task { try await session.send(.select) }
            trackTestTask(nextKey)
            try await writeEnqueued.wait { session.waitingWriteCount == 1 }
            await driver.socket.finishWrite()
            try await nextKey.value
            #expect(session.writeScope == originalScope)
        } else {
            try await resume(clock: clock, duration: .seconds(2))
            try await waitForState(session, .reconnecting(attempt: 1))
            #expect(!session.submitInput(.left, scope: originalScope))
            if case .success = await request.result { Issue.record("Stalled catalog reported a response") }
            try await resume(clock: clock, duration: .milliseconds(400))
            try await waitForWriteScope(session)
            let recovered = try #require(session.writeScope)
            #expect(recovered.deviceKey == originalScope.deviceKey)
            #expect(recovered.generation == originalScope.generation)
            #expect(recovered.connectionID != originalScope.connectionID)
            #expect(!session.submitInput(.left, scope: originalScope))
            #expect(await driver.socket.hasParkedWrite)
            try await session.send(.select)
            await driver.socket.finishWrite()
        }
        #expect(await driver.socket.frames == ["ed.installedApp.get", "KEY_ENTER"])
        #expect(await session.state == .connected(tv))
        await session.disconnect()
    }

    @Test("An unexpected command failure cancels an optional response wait")
    func unexpectedCommandFailureCancelsConveniences() async throws {
        let tv = try documentationTV(address: "192.0.2.90", reportedDeviceID: "synthetic-unexpected-tv")
        let clock = ManualRemoteSessionClock()
        let now = ManualInputTime()
        let driver = OrderedCommandFixture(parkedPreflights: [], failCommands: true, clock: clock)
        let session = makeTestSession(
            driver: driver, clock: clock, initialState: .connected(tv), commandNow: { now.read() })
        let request = Task { try await session.convenience(.apps, expectedDeviceKey: tv.stableDeviceKey) }
        trackTestTask(request)
        try await driver.changes.wait { await driver.catalogFrameSent }
        await #expect(throws: OrderedCommandFixture.UnexpectedFailure.self) {
            try await session.send(.select, activityStartedAt: now.read())
        }
        #expect(await session.state == .failed(.unexpected))
        await #expect(throws: CancellationError.self) { try await request.value }
        await session.disconnect()
    }

    @Test("The native activation path without a physical press submits exactly one tap")
    func voiceOverActivationSubmitsOneTap() async throws {
        let tv = try documentationTV(address: "192.0.2.85", reportedDeviceID: "synthetic-activation-tv")
        let driver = OrderedCommandFixture(parkedPreflights: [])
        let now = ManualInputTime()
        let session = makeTestSession(
            driver: driver, initialState: .connected(tv), commandNow: { now.read() })
        let scope = try #require(session.writeScope)
        var feedback = RemoteRepeatFeedback()
        let hold = feedback.activation()

        #expect(hold == nil)
        #expect(session.submitInput(.down, scope: scope, lifetime: hold))
        try await driver.changes.wait { await driver.commands.count == 1 }
        #expect(await driver.commands == [.down])
        #expect(feedback.ticks == 0)
        await session.disconnect()
    }

    @Test("Health checks stay paused until every concurrent command finishes")
    func healthWaitsForAllPendingCommands() async throws {
        let tv = try testTV(
            address: "192.168.10.20", reportedDeviceID: "synthetic-tv-a", model: "TEST_MODEL_A")
        let clock = ManualRemoteSessionClock()
        let driver = SuspendedCommandRemoteSessionDriver(tv: tv)
        let writeEnqueued = TestStateSignal()
        let session = makeTestSession(
            driver: driver,
            clock: clock,
            configuration: testConfiguration(
                commandTimeout: .seconds(9),
                reconnectDelays: [],
                healthCheckInterval: .seconds(5)
            ), onWriteEnqueued: { writeEnqueued.notify() })
        await session.connect(to: tv.address.rawValue)
        var starts = driver.commandStarts.makeAsyncIterator()

        let first = Task { try await session.send(.up) }
        trackTestTask(first)
        try #require(await starts.next() != nil)
        let second = Task { try await session.send(.down) }
        trackTestTask(second)
        try await writeEnqueued.wait { session.waitingWriteCount == 1 }
        #expect(!(await clock.pendingSleeps.contains(.seconds(5))))

        await driver.completeCommand()
        try await first.value
        try #require(await starts.next() != nil)
        #expect(!(await clock.pendingSleeps.contains(.seconds(5))))

        await driver.completeCommand()
        try await second.value
        try await clock.changes.wait { await clock.pendingSleeps.contains(.seconds(5)) }
        await session.disconnect()
    }

    @Test("A late timed-out write keeps its slot until it finishes and is never replayed")
    func timedOutCommandCannotOverlapTheNextWrite() async throws {
        let tv = try testTV(
            address: "192.168.10.20", reportedDeviceID: "synthetic-tv-a", model: "TEST_MODEL_A")
        let clock = ManualRemoteSessionClock()
        let now = ManualInputTime()
        let driver = StubbornCommandRemoteSessionDriver(tv: tv)
        let writeEnqueued = TestStateSignal()
        let session = makeTestSession(
            driver: driver,
            clock: clock,
            configuration: testConfiguration(
                commandTimeout: .seconds(4),
                reconnectDelays: []
            ),
            commandNow: { now.read() }, onWriteEnqueued: { writeEnqueued.notify() })
        await session.connect(to: tv.address.rawValue)
        var starts = driver.commandStarts.makeAsyncIterator()

        let first = Task { try await session.send(.up, activityStartedAt: now.read()) }
        trackTestTask(first)
        try #require(await starts.next() != nil)
        let second = Task { try await session.send(.down, activityStartedAt: now.read()) }
        trackTestTask(second)
        try await writeEnqueued.wait { session.waitingWriteCount == 1 }
        try await resume(clock: clock, duration: .seconds(4))
        await #expect(throws: RemoteSessionControllerError.timedOut(.send)) {
            try await first.value
        }
        await #expect(throws: CancellationError.self) {
            try await second.value
        }
        #expect(await driver.receivedCommands == [.up])

        await session.connect(to: tv.address.rawValue)
        let recoveredCommand = Task { try await session.send(.left, activityStartedAt: now.read()) }
        trackTestTask(recoveredCommand)
        try await clock.changes.wait { await clock.pendingSleeps.contains(.seconds(3)) }
        #expect(await driver.receivedCommands == [.up])

        await driver.completeCommand()
        try #require(await starts.next() != nil)
        #expect(await driver.receivedCommands == [.up, .left])
        await driver.completeCommand()
        try await recoveredCommand.value
    }

    @Test("Disconnect returns at its deadline and cancels stalled cleanup")
    func disconnectTimeoutIsEnforced() async throws {
        let tv = try testTV(
            address: "192.168.10.20", reportedDeviceID: "synthetic-tv-a", model: "TEST_MODEL_A")
        let clock = ManualRemoteSessionClock()
        let driver = SuspendedDisconnectRemoteSessionDriver(tv: tv)
        let session = makeTestSession(
            driver: driver,
            clock: clock,
            configuration: testConfiguration(
                disconnectTimeout: .seconds(4),
                reconnectDelays: []
            )
        )
        await session.connect(to: tv.address.rawValue)

        let disconnect = Task {
            await session.disconnect()
        }
        trackTestTask(disconnect)
        var starts = driver.disconnectStarts.makeAsyncIterator()
        try #require(await starts.next() != nil)
        try await resume(clock: clock, duration: .seconds(4))
        await disconnect.value

        #expect(await session.state == .idle)
        try await driver.changes.wait { await driver.cancelledDisconnectCount == 1 }
        #expect(await driver.cancelledDisconnectCount == 1)
    }

    @Test("Automatic recovery is visible while failed-command teardown is suspended")
    func reconnectStatePrecedesSuspendedCommandTeardown() async throws {
        let tv = try testTV(
            address: "192.168.10.20", reportedDeviceID: "synthetic-tv-a", model: "TEST_MODEL_A")
        let clock = ManualRemoteSessionClock()
        let driver = SuspendedDisconnectRemoteSessionDriver(tv: tv, failsCommands: true)
        let session = makeTestSession(
            driver: driver,
            clock: clock,
            configuration: testConfiguration(
                disconnectTimeout: .seconds(4),
                reconnectDelays: [.seconds(2)]
            )
        )
        await session.connect(to: tv.address.rawValue)

        let command = Task { try await session.send(.select) }
        trackTestTask(command)
        var starts = driver.disconnectStarts.makeAsyncIterator()
        try #require(await starts.next() != nil)

        #expect(await session.state == .reconnecting(attempt: 1))
        try await resume(clock: clock, duration: .seconds(4))
        await #expect(throws: SamsungConnectionError.notConnected) {
            try await command.value
        }
        try await clock.changes.wait { await clock.pendingSleeps.contains(.seconds(2)) }
        await session.disconnect()
    }

    @Test("A timed out teardown cannot overlap the next connection")
    func delayedTeardownRemainsSerializedBeforeReconnect() async throws {
        let tv = try testTV(
            address: "192.168.10.20", reportedDeviceID: "synthetic-tv-a", model: "TEST_MODEL_A")
        let clock = ManualRemoteSessionClock()
        let driver = ControlledPairingRemovalDriver(tv: tv)
        let session = makeTestSession(
            driver: driver,
            clock: clock,
            configuration: testConfiguration(
                disconnectTimeout: .seconds(4),
                reconnectDelays: []
            )
        )
        await session.connect(to: tv.address.rawValue)
        var disconnectStarts = driver.disconnectStarts.makeAsyncIterator()

        let reconnect = Task { await session.connect(to: tv.address.rawValue) }
        trackTestTask(reconnect)
        try #require(await disconnectStarts.next() != nil)
        try await resume(clock: clock, duration: .seconds(4))
        try await clock.changes.wait { await clock.pendingSleeps.contains(.seconds(4)) }
        #expect(await driver.callLog == ["connect", "disconnect-start"])

        await driver.completeDisconnect()
        await reconnect.value
        #expect(
            await driver.callLog == [
                "connect", "disconnect-start", "disconnect-finish", "connect",
            ]
        )
    }

    @Test("Late background teardown completion resumes foreground recovery")
    func lateBackgroundTeardownCompletionSchedulesReconnect() async throws {
        let tv = try testTV(
            address: "192.168.10.20", reportedDeviceID: "synthetic-tv-a", model: "TEST_MODEL_A")
        let clock = ManualRemoteSessionClock()
        let driver = ControlledPairingRemovalDriver(tv: tv)
        let session = makeTestSession(
            driver: driver,
            clock: clock,
            configuration: testConfiguration(
                disconnectTimeout: .seconds(4),
                reconnectDelays: [.seconds(2)]
            )
        )
        await session.connect(to: tv.address.rawValue)
        var disconnectStarts = driver.disconnectStarts.makeAsyncIterator()

        await session.applicationDidEnterBackground()
        try #require(await disconnectStarts.next() != nil)
        await session.applicationWillEnterForeground()
        try await waitForState(session, .reconnecting(attempt: 1))
        try await resume(clock: clock, duration: .seconds(4))
        try await waitForState(session, .failed(.timedOut(.disconnect)))
        await driver.completeDisconnect()
        try await waitForState(session, .reconnecting(attempt: 1))
        try await resume(clock: clock, duration: .seconds(2))
        try await waitForState(session, .connected(tv))
        #expect(
            await driver.callLog == [
                "connect", "disconnect-start", "disconnect-finish", "connect",
            ]
        )
        await session.disconnect()
    }

    @Test("Cancellation-fast background teardown still resumes foreground recovery")
    func cancelledBackgroundTeardownSchedulesReconnect() async throws {
        let tv = try testTV(
            address: "192.168.10.20", reportedDeviceID: "synthetic-tv-a", model: "TEST_MODEL_A")
        let clock = ManualRemoteSessionClock()
        let driver = SuspendedDisconnectRemoteSessionDriver(tv: tv)
        let session = makeTestSession(
            driver: driver,
            clock: clock,
            configuration: testConfiguration(
                disconnectTimeout: .seconds(4),
                reconnectDelays: [.seconds(2)]
            )
        )
        await session.connect(to: tv.address.rawValue)
        var disconnectStarts = driver.disconnectStarts.makeAsyncIterator()

        await session.applicationDidEnterBackground()
        try #require(await disconnectStarts.next() != nil)
        await session.applicationWillEnterForeground()
        try await resume(clock: clock, duration: .seconds(4))

        try await driver.changes.wait { await driver.cancelledDisconnectCount == 1 }
        try await clock.changes.wait { await clock.pendingSleeps.contains(.seconds(2)) }
        #expect(await session.state == .reconnecting(attempt: 1))
        try await resume(clock: clock, duration: .seconds(2))
        try await waitForState(session, .connected(tv))
    }
}

private enum MockConnectionFailure: Sendable {
    case offline
    case denied
    case savedPairingRejected
    case certificateChanged
    case unsupported
    case sonyPairingTimedOut
    case sonyRemoteHandshakeTimedOut
    case vizioIdentityChanged
    case vizioUnrecognizedDeviceInfo
    case samsungDeviceInfoUnavailable
    case samsungDeviceInfoInvalid
    case samsungPairingBusy
}

private enum MockConnectionOutcome: Sendable {
    case success(tv: PairedSamsungTV, announcesPairing: Bool)
    case failure(MockConnectionFailure)
}

private enum PendingHealthCancellationAction: Equatable {
    case background
    case disconnect
    case replaceSession
}

private actor LifecycleHandshakeFixture: RemoteSessionDriving {
    nonisolated let changes = TestStateSignal()
    private let current: ConnectedTV
    private let stale: ConnectedTV
    private var parkedHandshake: ParkedTestContinuation<Void, Never>? { didSet { changes.notify() } }
    private(set) var connectionCount = 0 { didSet { changes.notify() } }
    private(set) var cancelledParkedHandshake = false { didSet { changes.notify() } }
    private(set) var didFinishParkedHandshake = false { didSet { changes.notify() } }

    var isParked: Bool { parkedHandshake != nil }

    init(current: ConnectedTV, stale: ConnectedTV) {
        self.current = current
        self.stale = stale
    }

    func connect(
        addressText: String,
        onWaitingForApproval: @escaping @Sendable @MainActor () async -> Void
    ) async throws -> ConnectedTV {
        connectionCount += 1
        guard connectionCount == 2 else { return current }
        await withTaskCancellationHandler {
            await withParkedTestContinuation { parkedHandshake = $0 }
        } onCancel: {
            Task { await self.recordCancellation() }
        }
        didFinishParkedHandshake = true
        return stale
    }

    func finishParkedHandshake() {
        let continuation = parkedHandshake
        parkedHandshake = nil
        continuation?.resume()
    }

    private func recordCancellation() { cancelledParkedHandshake = true }
    func send(_ command: RemoteCommand) {}
    func forget(addressText: String) {}
    func disconnect() {}
}

private struct SamsungPeerFixture {
    let liveness: TVPeerLiveness
    let ping: SamsungPingProbeHarness

    init(now: ManualInputTime = ManualInputTime()) {
        let ping = SamsungPingProbeHarness()
        DeterministicTestResources.onCancel { ping.complete(error: CancellationError()) }
        self.ping = ping
        liveness = TVPeerLiveness(
            now: { now.read() }, probe: { _ in try await SamsungPingProbe.run(ping.install) })
    }
}

private actor SamsungLivenessDriver: RemoteSessionDriving {
    nonisolated let changes = TestStateSignal()
    private let tv: ConnectedTV
    private var sockets: [SamsungPeerFixture]
    private var activeSocket: SamsungPeerFixture?
    private let stallsObservation: Bool
    private let suspendedCommand: RemoteCommand?
    private var pendingWrite: ParkedTestContinuation<Void, Error>? { didSet { changes.notify() } }
    private(set) var connectCallCount = 0
    private(set) var observationCalls = 0 { didSet { changes.notify() } }
    private(set) var expiredObservations = 0 { didSet { changes.notify() } }
    private(set) var sentCommands: [RemoteCommand] = []

    init(
        tv: ConnectedTV, sockets: [SamsungPeerFixture], stallsObservation: Bool = false,
        suspendedCommand: RemoteCommand? = nil
    ) {
        self.suspendedCommand = suspendedCommand
        self.tv = tv
        self.sockets = sockets
        self.stallsObservation = stallsObservation
    }

    func connect(
        addressText: String,
        onWaitingForApproval: @escaping @Sendable @MainActor () async -> Void
    ) async throws -> ConnectedTV {
        connectCallCount += 1
        guard !sockets.isEmpty else { throw SamsungConnectionError.unavailable }
        activeSocket = sockets.removeFirst()
        return tv
    }

    func peerLiveness() async -> TVPeerLiveness? { activeSocket?.liveness }

    func sessionObservation() async throws -> TVSessionObservation? {
        observationCalls += 1
        guard stallsObservation else { return nil }
        await waitForTestCancellation()
        expiredObservations += 1
        throw CancellationError()
    }

    var hasSuspendedWrite: Bool { pendingWrite != nil }

    func send(_ command: RemoteCommand) async throws {
        sentCommands.append(command)
        if command == suspendedCommand {
            try await withParkedTestThrowingContinuation { pendingWrite = $0 }
        }
    }

    func finishWrite(_ result: Result<Void, Error>) {
        let write = pendingWrite
        pendingWrite = nil
        write?.resume(with: result)
    }

    func forget(addressText: String) {}

    func disconnect() {
        activeSocket?.liveness.close()
        activeSocket = nil
    }
}

private actor SyntheticSamsungFrameReceiver {
    nonisolated let changes = TestStateSignal()
    private var didReceiveFrame = false
    private var eof: ParkedTestContinuation<URLSessionWebSocketTask.Message, Error>? {
        didSet { changes.notify() }
    }
    var isWaitingForEOF: Bool { eof != nil }

    func receive() async throws -> URLSessionWebSocketTask.Message {
        if !didReceiveFrame {
            didReceiveFrame = true
            return .string(#"{"event":"synthetic.activity","data":{}}"#)
        }
        return try await withParkedTestThrowingContinuation { eof = $0 }
    }

    func finish() {
        eof?.resume(throwing: URLError(.networkConnectionLost))
        eof = nil
    }
}

private actor SuspendedHealthRemoteSessionDriver: RemoteSessionDriving {
    nonisolated let changes = TestStateSignal()
    nonisolated let healthCheckStarts: AsyncStream<Void>
    private let healthCheckStartsContinuation: AsyncStream<Void>.Continuation
    private var televisions: [ConnectedTV]
    private var healthContinuation: ParkedTestContinuation<Void, Error>?
    private(set) var cancelledHealthCheckCount = 0 { didSet { changes.notify() } }
    private(set) var sentCommands: [RemoteCommand] = []

    init(televisions: [ConnectedTV]) {
        self.televisions = televisions
        (healthCheckStarts, healthCheckStartsContinuation) = AsyncStream.makeStream()
    }

    func connect(
        addressText: String,
        onWaitingForApproval: @escaping @Sendable @MainActor () async -> Void
    ) throws -> ConnectedTV {
        guard !televisions.isEmpty else { throw SamsungConnectionError.unavailable }
        return televisions.removeFirst()
    }

    func checkConnection() async throws {
        try await withTaskCancellationHandler {
            try await withParkedTestThrowingContinuation {
                (continuation: ParkedTestContinuation<Void, Error>) in
                if Task.isCancelled {
                    cancelledHealthCheckCount += 1
                    continuation.resume(throwing: CancellationError())
                } else {
                    healthContinuation = continuation
                    // Signal only after cancellation has a continuation to release.
                    healthCheckStartsContinuation.yield()
                }
            }
        } onCancel: {
            Task { await self.cancelHealthCheck() }
        }
    }

    func send(_ command: RemoteCommand) {
        sentCommands.append(command)
    }
    func forget(addressText: String) {}
    func disconnect() {}

    private func cancelHealthCheck() {
        guard let healthContinuation else { return }
        self.healthContinuation = nil
        cancelledHealthCheckCount += 1
        healthContinuation.resume(throwing: CancellationError())
    }
}

private actor MockRemoteSessionDriver: RemoteSessionDriving {
    nonisolated let changes = TestStateSignal()
    private var outcomes: [MockConnectionOutcome]
    private let textSendError: SamsungConnectionError?
    private var healthFailures: [SamsungConnectionError]
    private(set) var connectCallCount = 0 { didSet { changes.notify() } }
    private(set) var activeConnectionCount = 0
    private(set) var maximumActiveConnectionCount = 0
    private(set) var forgottenAddresses: [String] = []
    private(set) var sentTextCharacterCounts: [Int] = []
    private(set) var presentedTargets: [TVConnectionTarget] = []
    private(set) var healthCheckCallCount = 0 { didSet { changes.notify() } }
    private(set) var activeSessionDisconnectCallCount = 0 { didSet { changes.notify() } }
    private(set) var sentCommands: [RemoteCommand] = []

    init(
        outcomes: [MockConnectionOutcome],
        textSendError: SamsungConnectionError? = nil,
        healthFailures: [SamsungConnectionError] = []
    ) {
        self.outcomes = outcomes
        self.textSendError = textSendError
        self.healthFailures = healthFailures
    }

    func connect(
        addressText: String,
        onWaitingForApproval: @escaping @Sendable @MainActor () async -> Void
    ) async throws -> PairedSamsungTV {
        connectCallCount += 1
        guard !outcomes.isEmpty else { throw SamsungConnectionError.unavailable }
        let outcome = outcomes.removeFirst()
        switch outcome {
        case .success(let tv, let announcesPairing):
            if announcesPairing {
                await onWaitingForApproval()
            }
            activeConnectionCount += 1
            maximumActiveConnectionCount = max(maximumActiveConnectionCount, activeConnectionCount)
            return tv
        case .failure(.offline):
            throw SamsungConnectionError.unavailable
        case .failure(.denied):
            throw SamsungConnectionError.denied
        case .failure(.savedPairingRejected):
            throw SamsungPairingCoordinatorError.savedPairingRejected
        case .failure(.certificateChanged):
            throw SamsungPairingCoordinatorError.certificateChanged
        case .failure(.unsupported):
            throw SamsungPairingCoordinatorError.unsupportedTokenAuthentication
        case .failure(.sonyPairingTimedOut):
            throw SonyPairingCoordinatorError.pairingTimedOut
        case .failure(.sonyRemoteHandshakeTimedOut):
            throw SonyPairingCoordinatorError.remoteHandshakeTimedOut
        case .failure(.vizioIdentityChanged):
            throw VizioPairingCoordinatorError.deviceIdentityChanged
        case .failure(.vizioUnrecognizedDeviceInfo):
            throw VizioPairingCoordinatorError.unrecognizedDeviceInfo
        case .failure(.samsungDeviceInfoUnavailable):
            throw SamsungDeviceInfoError.unavailable
        case .failure(.samsungDeviceInfoInvalid):
            throw SamsungDeviceInfoError.invalidResponse
        case .failure(.samsungPairingBusy):
            throw SamsungPairingCoordinatorError.pairingInProgress
        }
    }

    func connect(
        to target: TVConnectionTarget,
        onWaitingForApproval: @escaping @Sendable @MainActor () async -> Void
    ) async throws -> PairedSamsungTV {
        presentedTargets.append(target)
        return try await connect(
            addressText: target.address.rawValue,
            onWaitingForApproval: onWaitingForApproval
        )
    }

    func send(_ command: RemoteCommand) async throws {
        sentCommands.append(command)
    }

    func checkConnection() throws {
        healthCheckCallCount += 1
        if !healthFailures.isEmpty {
            throw healthFailures.removeFirst()
        }
    }

    func sendText(_ input: RemoteTextInput) async throws {
        if let textSendError {
            throw textSendError
        }
        sentTextCharacterCounts.append(input.value.count)
    }

    func forget(addressText: String) async throws {
        forgottenAddresses.append(addressText)
    }

    func disconnect() {
        if activeConnectionCount > 0 {
            activeSessionDisconnectCallCount += 1
        }
        activeConnectionCount = max(0, activeConnectionCount - 1)
    }
}

private actor SwitchingRemoteSessionDriver: RemoteSessionDriving {
    nonisolated let connectionStarts: AsyncStream<PrivateIPv4Address>
    private let connectionStartsContinuation: AsyncStream<PrivateIPv4Address>.Continuation
    private let suspendedAddress: PrivateIPv4Address
    private let successfulTV: PairedSamsungTV
    private var suspendedContinuations: [UUID: ParkedTestContinuation<Void, Error>] = [:]
    private var activeConnectionCount = 0
    private(set) var maximumActiveConnectionCount = 0
    private(set) var cancelledConnectionCount = 0

    init(suspendedAddress: PrivateIPv4Address, successfulTV: PairedSamsungTV) {
        self.suspendedAddress = suspendedAddress
        self.successfulTV = successfulTV
        let (stream, continuation) = AsyncStream<PrivateIPv4Address>.makeStream()
        connectionStarts = stream
        connectionStartsContinuation = continuation
    }

    func connect(
        addressText: String,
        onWaitingForApproval: @escaping @Sendable @MainActor () async -> Void
    ) async throws -> PairedSamsungTV {
        let address = try PrivateIPv4Address(addressText)
        activeConnectionCount += 1
        maximumActiveConnectionCount = max(maximumActiveConnectionCount, activeConnectionCount)
        connectionStartsContinuation.yield(address)

        if address == suspendedAddress {
            let id = UUID()
            do {
                try await withTaskCancellationHandler {
                    try await withParkedTestThrowingContinuation {
                        (continuation: ParkedTestContinuation<Void, Error>) in
                        suspendedContinuations[id] = continuation
                    }
                } onCancel: { [weak self] in
                    Task {
                        await self?.cancelSuspendedConnection(id)
                    }
                }
            } catch {
                throw error
            }
        }

        activeConnectionCount -= 1
        return successfulTV
    }

    func send(_ command: RemoteCommand) async throws {}

    func forget(addressText: String) async throws {}

    func disconnect() {
        // The driver's teardown closes the old transport even if its cancellation callback is still queued.
        for id in Array(suspendedContinuations.keys) { cancelSuspendedConnection(id) }
    }

    private func cancelSuspendedConnection(_ id: UUID) {
        guard let continuation = suspendedContinuations.removeValue(forKey: id) else { return }
        activeConnectionCount -= 1
        cancelledConnectionCount += 1
        continuation.resume(throwing: CancellationError())
    }
}

private actor SuspendedRemoteSessionDriver: RemoteSessionDriving {
    nonisolated let changes = TestStateSignal()
    nonisolated let connectionStarts: AsyncStream<Void>
    private let connectionStartsContinuation: AsyncStream<Void>.Continuation
    private var continuations: [UUID: ParkedTestContinuation<Void, Error>] = [:]
    private let announcesPairing: Bool
    private(set) var cancelledConnectionCount = 0
    private(set) var connectionStartCount = 0 { didSet { changes.notify() } }

    init(announcesPairing: Bool = false) {
        self.announcesPairing = announcesPairing
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        connectionStarts = stream
        connectionStartsContinuation = continuation
    }

    func connect(
        addressText: String,
        onWaitingForApproval: @escaping @Sendable @MainActor () async -> Void
    ) async throws -> PairedSamsungTV {
        connectionStartCount += 1
        if announcesPairing {
            await onWaitingForApproval()
        }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withParkedTestThrowingContinuation {
                (continuation: ParkedTestContinuation<Void, Error>) in
                continuations[id] = continuation
                connectionStartsContinuation.yield()
            }
        } onCancel: { [weak self] in
            Task {
                await self?.cancel(id)
            }
        }
        throw SamsungConnectionError.unavailable
    }

    func send(_ command: RemoteCommand) async throws {}

    func forget(addressText: String) async throws {}

    func disconnect() {}

    func failPendingConnection() {
        let pending = Array(continuations.values)
        continuations.removeAll()
        for continuation in pending { continuation.resume(throwing: SamsungConnectionError.unavailable) }
    }

    private func cancel(_ id: UUID) {
        guard let continuation = continuations.removeValue(forKey: id) else { return }
        cancelledConnectionCount += 1
        continuation.resume(throwing: CancellationError())
    }
}

private enum SyntheticForgetError: Error {
    case failed
}

private actor CredentialRemovalFailureDriver: RemoteSessionDriving {
    private let tv: PairedSamsungTV
    private(set) var commands: [RemoteCommand] = []

    /// Creates a connected fixture whose credential removal always fails.
    init(tv: PairedSamsungTV) {
        self.tv = tv
    }

    /// Returns the fixed connected television.
    func connect(
        addressText: String,
        onWaitingForApproval: @escaping @Sendable @MainActor () async -> Void
    ) async throws -> PairedSamsungTV {
        tv
    }

    /// Accepts commands so the test can keep its session connected.
    func send(_ command: RemoteCommand) async throws {
        commands.append(command)
    }

    /// Simulates a Keychain deletion failure.
    func forget(addressText: String) async throws {
        throw SyntheticForgetError.failed
    }

    /// Simulates the same Keychain failure through the non-destructive API.
    func removeCredential(
        addressText: String,
        reportedDeviceID: String?,
        brand: TVBrand
    ) async throws {
        throw SyntheticForgetError.failed
    }

    /// Provides a no-op transport teardown for the isolated fixture.
    func disconnect() {}
}

private actor SuspendedForgetRemoteSessionDriver: RemoteSessionDriving {
    nonisolated let forgetStarts: AsyncStream<Void>
    private let forgetStartsContinuation: AsyncStream<Void>.Continuation
    private let tv: PairedSamsungTV
    private var forgetContinuation: ParkedTestContinuation<Void, Error>?
    private(set) var connectCallCount = 0
    private(set) var cancelledForgetCount = 0
    private(set) var callLog: [String] = []

    init(tv: PairedSamsungTV) {
        self.tv = tv
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        forgetStarts = stream
        forgetStartsContinuation = continuation
    }

    func connect(
        addressText: String,
        onWaitingForApproval: @escaping @Sendable @MainActor () async -> Void
    ) async throws -> PairedSamsungTV {
        connectCallCount += 1
        callLog.append("connect")
        return tv
    }

    func send(_ command: RemoteCommand) async throws {}

    func forget(addressText: String) async throws {
        callLog.append("forget-start")
        try await withTaskCancellationHandler {
            try await withParkedTestThrowingContinuation { continuation in
                forgetContinuation = continuation
                forgetStartsContinuation.yield()
            }
        } onCancel: { [weak self] in
            Task {
                await self?.cancelForget()
            }
        }
        callLog.append("forget-finish")
    }

    func disconnect() {}

    func failForget() {
        forgetContinuation?.resume(throwing: SyntheticForgetError.failed)
        forgetContinuation = nil
        forgetStartsContinuation.finish()
    }

    func completeForget() {
        forgetContinuation?.resume()
        forgetContinuation = nil
        forgetStartsContinuation.finish()
    }

    private func cancelForget() {
        guard let forgetContinuation else { return }
        self.forgetContinuation = nil
        cancelledForgetCount += 1
        forgetContinuation.resume(throwing: CancellationError())
        forgetStartsContinuation.finish()
    }
}

private actor ControlledPairingRemovalDriver: RemoteSessionDriving {
    nonisolated let changes = TestStateSignal()
    nonisolated let disconnectStarts: AsyncStream<Void>
    nonisolated let forgetStarts: AsyncStream<Void>
    private let disconnectStartsContinuation: AsyncStream<Void>.Continuation
    private let forgetStartsContinuation: AsyncStream<Void>.Continuation
    private let tv: PairedSamsungTV
    private var disconnectContinuation: ParkedTestContinuation<Void, Never>?
    private var forgetContinuation: ParkedTestContinuation<Void, Never>?
    private var shouldSuspendDisconnect = true
    private var hasConnected = false
    private(set) var callLog: [String] = [] { didSet { changes.notify() } }
    private(set) var disconnectInvocationCount = 0 { didSet { changes.notify() } }

    init(tv: PairedSamsungTV) {
        self.tv = tv
        (disconnectStarts, disconnectStartsContinuation) = AsyncStream.makeStream()
        (forgetStarts, forgetStartsContinuation) = AsyncStream.makeStream()
    }

    func connect(
        addressText: String,
        onWaitingForApproval: @escaping @Sendable @MainActor () async -> Void
    ) async throws -> PairedSamsungTV {
        callLog.append("connect")
        hasConnected = true
        return tv
    }

    func send(_ command: RemoteCommand) async throws {}

    func forget(addressText: String) async throws {
        callLog.append("forget-start")
        await withParkedTestContinuation { continuation in
            forgetContinuation = continuation
            forgetStartsContinuation.yield()
        }
        callLog.append("forget-finish")
    }

    func disconnect() async {
        disconnectInvocationCount += 1
        guard hasConnected else { return }
        hasConnected = false
        callLog.append("disconnect-start")
        if shouldSuspendDisconnect {
            shouldSuspendDisconnect = false
            await withParkedTestContinuation { continuation in
                disconnectContinuation = continuation
                disconnectStartsContinuation.yield()
            }
        }
        callLog.append("disconnect-finish")
    }

    func completeDisconnect() {
        disconnectContinuation?.resume()
        disconnectContinuation = nil
    }

    func completeForget() {
        forgetContinuation?.resume()
        forgetContinuation = nil
    }
}

private actor SuspendedTextRemoteSessionDriver: RemoteSessionDriving {
    nonisolated let textStarts: AsyncStream<Void>
    private let textStartsContinuation: AsyncStream<Void>.Continuation
    private let tv: PairedSamsungTV
    private var textContinuation: ParkedTestContinuation<Void, Error>?
    nonisolated let changes = TestStateSignal()
    private(set) var cancelledTextCount = 0 { didSet { changes.notify() } }

    init(tv: PairedSamsungTV) {
        self.tv = tv
        (textStarts, textStartsContinuation) = AsyncStream.makeStream()
    }

    func connect(
        addressText: String,
        onWaitingForApproval: @escaping @Sendable @MainActor () async -> Void
    ) async throws -> PairedSamsungTV {
        tv
    }

    func send(_ command: RemoteCommand) async throws {}

    func sendText(_ input: RemoteTextInput) async throws {
        try await withTaskCancellationHandler {
            try await withParkedTestThrowingContinuation { continuation in
                textContinuation = continuation
                textStartsContinuation.yield()
            }
        } onCancel: { [weak self] in
            Task {
                await self?.cancelText()
            }
        }
    }

    func forget(addressText: String) async throws {}

    func disconnect() {}

    private func cancelText() {
        guard let textContinuation else { return }
        self.textContinuation = nil
        cancelledTextCount += 1
        textContinuation.resume(throwing: CancellationError())
        textStartsContinuation.finish()
    }
}

private actor SuspendedCommandRemoteSessionDriver: RemoteSessionDriving {
    nonisolated let commandStarts: AsyncStream<Void>
    private let commandStartsContinuation: AsyncStream<Void>.Continuation
    private let tv: PairedSamsungTV
    private let replacement: PairedSamsungTV?
    private var commandContinuations: [UUID: ParkedTestContinuation<Void, Error>] = [:]
    nonisolated let changes = TestStateSignal()
    private(set) var cancelledCommandCount = 0 { didSet { changes.notify() } }
    private(set) var receivedCommands: [RemoteCommand] = []

    init(tv: PairedSamsungTV, replacement: PairedSamsungTV? = nil) {
        self.tv = tv
        self.replacement = replacement
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        commandStarts = stream
        commandStartsContinuation = continuation
    }

    func connect(
        addressText: String,
        onWaitingForApproval: @escaping @Sendable @MainActor () async -> Void
    ) async throws -> PairedSamsungTV {
        if let replacement, replacement.address.rawValue == addressText { return replacement }
        return tv
    }

    func send(_ command: RemoteCommand) async throws {
        let id = UUID()
        receivedCommands.append(command)
        commandStartsContinuation.yield()
        try await withTaskCancellationHandler {
            try await withParkedTestThrowingContinuation {
                (continuation: ParkedTestContinuation<Void, Error>) in
                commandContinuations[id] = continuation
            }
        } onCancel: { [weak self] in
            Task {
                await self?.cancelCommand(id)
            }
        }
    }

    func forget(addressText: String) async throws {}

    func disconnect() {}

    func completeCommand() {
        guard let id = commandContinuations.keys.first,
            let continuation = commandContinuations.removeValue(forKey: id)
        else { return }
        continuation.resume()
    }

    private func cancelCommand(_ id: UUID) {
        guard let continuation = commandContinuations.removeValue(forKey: id) else { return }
        cancelledCommandCount += 1
        continuation.resume(throwing: CancellationError())
    }
}

private final class ManualInputTime: @unchecked Sendable {
    private let lock = NSLock()
    private var time = ContinuousClock.now

    func read() -> ContinuousClock.Instant { lock.withLock { time } }

    func advance(by duration: Duration) { lock.withLock { time = time.advanced(by: duration) } }
}

private actor OrderedCommandFixture: RemoteSessionDriving {
    nonisolated let changes = TestStateSignal()
    struct UnexpectedFailure: Error {}

    let catalog: SamsungAppListQuery
    private let parkedPreflights: Set<Int>
    private let failCommands: Bool
    private var preflight: ParkedTestContinuation<Void, Never>? { didSet { changes.notify() } }
    private(set) var preflightCount = 0 { didSet { changes.notify() } }
    private(set) var disconnectCount = 0
    private(set) var catalogFrameSent = false { didSet { changes.notify() } }
    private(set) var commands: [RemoteCommand] = [] { didSet { changes.notify() } }

    init(
        parkedPreflights: Set<Int> = [1], failCommands: Bool = false,
        clock: any RemoteSessionClock = ManualRemoteSessionClock()
    ) {
        catalog = SamsungAppListQuery(clock: clock)
        self.parkedPreflights = parkedPreflights
        self.failCommands = failCommands
    }

    var hasParkedPreflight: Bool { preflight != nil }

    func isPreflightParked(number: Int) -> Bool {
        preflightCount == number && preflight != nil
    }

    func cancellationInvalidatesConnection() async -> Bool {
        preflightCount += 1
        if parkedPreflights.contains(preflightCount) {
            await withParkedTestContinuation { preflight = $0 }
        }
        return false
    }

    func releasePreflight() {
        preflight?.resume()
        preflight = nil
    }

    func send(_ command: RemoteCommand) throws {
        try RemoteCommandWriteContext.check()
        if failCommands { throw UnexpectedFailure() }
        commands.append(command)
    }

    func convenience(_ request: TVConvenienceRequest, scheduleWrite: @escaping TVConvenienceWriteScheduler)
        async throws -> TVConvenienceResponse
    {
        let apps = try await catalog.query { beginWrite in
            _ = try await scheduleWrite(.catalogFrame) {
                try await self.recordCatalogFrame(beginWrite: beginWrite)
            }
        }
        if request.changesTVState { return try await scheduleWrite(.mutation) { .sent } }
        return .apps(apps)
    }

    private func recordCatalogFrame(beginWrite: SamsungAppListQuery.StartWrite) throws
        -> TVConvenienceResponse
    {
        try RemoteCommandWriteContext.check()
        try beginWrite()
        catalogFrameSent = true
        return .sent
    }

    func connect(addressText: String, onWaitingForApproval: @Sendable @MainActor () async -> Void)
        async throws -> ConnectedTV
    {
        throw TVSessionDriverError.notConnected
    }

    func forget(addressText: String) {}
    func disconnect() { disconnectCount += 1 }
}

private actor SamsungSocketSessionFixture: RemoteSessionDriving {
    let socket: SamsungSocketProbe
    private let transport: SamsungCommandTransport
    private let clock: any RemoteSessionClock
    private let tv: ConnectedTV
    private let availableApp: TVAppShortcut?
    private let catalogReply: TVAppShortcut?

    init(
        tv: ConnectedTV, parkedFrame: String, clock: any RemoteSessionClock,
        availableApp: TVAppShortcut? = nil, catalogReply: TVAppShortcut? = nil
    ) {
        self.tv = tv
        self.clock = clock
        self.availableApp = availableApp
        self.catalogReply = catalogReply
        let probe = SamsungSocketProbe(parkedFrame: parkedFrame)
        socket = probe
        transport = SamsungCommandTransport { _, frame in try await probe.send(frame) }
    }

    func connect(addressText: String, onWaitingForApproval: @Sendable @MainActor () async -> Void)
        async throws -> ConnectedTV
    {
        let session = URLSession(configuration: .ephemeral)
        let url = URL(string: "wss://192.0.2.89:8002/synthetic")!
        let query = SamsungAppListQuery(clock: clock)
        if let catalogReply {
            await socket.setCatalogReply { await query.receive(.success([catalogReply])) }
        }
        if let availableApp {
            _ = try await query.query {
                try $0()
                await query.receive(.success([availableApp]))
            }
        }
        await transport.installSocket(
            session.webSocketTask(with: url), in: session, liveness: TVPeerLiveness { _ in }, appQuery: query)
        return tv
    }

    func send(_ command: RemoteCommand) async throws { try await transport.send(command) }

    func sendText(_ input: RemoteTextInput) async throws { try await transport.sendText(input) }

    func convenience(_ request: TVConvenienceRequest, scheduleWrite: @escaping TVConvenienceWriteScheduler)
        async throws -> TVConvenienceResponse
    {
        try await transport.convenience(request, scheduleWrite: scheduleWrite)
    }

    func forget(addressText: String) {}

    func disconnect() async {
        await transport.disconnect()
    }
}

private actor SamsungSocketProbe {
    nonisolated let changes = TestStateSignal()
    private let parkedFrame: String
    private var catalogReply: (@Sendable () async -> Void)?
    private var pending: ParkedTestContinuation<Void, Never>? { didSet { changes.notify() } }
    private(set) var frames: [String] = [] { didSet { changes.notify() } }
    var hasParkedWrite: Bool { pending != nil }

    init(parkedFrame: String) { self.parkedFrame = parkedFrame }

    func setCatalogReply(_ reply: @escaping @Sendable () async -> Void) { catalogReply = reply }

    func send(_ frame: URLSessionWebSocketTask.Message) async throws {
        guard case .string(let text) = frame,
            let json = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
            let params = json["params"] as? [String: Any],
            let command = (params["event"] ?? params["TypeOfRemote"] ?? params["DataOfCmd"]) as? String
        else { throw SamsungConnectionError.invalidResponse }
        let frameName = command == "SendRemoteKey" ? params["DataOfCmd"] as? String ?? command : command
        frames.append(frameName)
        if frameName == "ed.installedApp.get" { await catalogReply?() }
        if frameName == parkedFrame {
            // Simulates a socket operation whose callback can outlive explicit teardown.
            await withParkedTestContinuation { pending = $0 }
        }
    }

    func finishWrite() {
        pending?.resume()
        pending = nil
    }
}

/// Models a socket write that does not finish immediately when its task is cancelled.
private actor StubbornCommandRemoteSessionDriver: RemoteSessionDriving {
    nonisolated let commandStarts: AsyncStream<Void>
    private let commandStartsContinuation: AsyncStream<Void>.Continuation
    private let tv: PairedSamsungTV
    private var commandContinuations: [ParkedTestContinuation<Void, Never>] = []
    private(set) var receivedCommands: [RemoteCommand] = []

    init(tv: PairedSamsungTV) {
        self.tv = tv
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        commandStarts = stream
        commandStartsContinuation = continuation
    }

    func connect(
        addressText: String,
        onWaitingForApproval: @escaping @Sendable @MainActor () async -> Void
    ) async throws -> PairedSamsungTV {
        tv
    }

    func send(_ command: RemoteCommand) async throws {
        receivedCommands.append(command)
        await withParkedTestContinuation { continuation in
            commandContinuations.append(continuation)
            commandStartsContinuation.yield()
        }
    }

    func forget(addressText: String) async throws {}

    func disconnect() {}

    func completeCommand() {
        guard !commandContinuations.isEmpty else { return }
        commandContinuations.removeFirst().resume()
    }
}

private actor SuspendedDisconnectRemoteSessionDriver: RemoteSessionDriving {
    nonisolated let changes = TestStateSignal()
    nonisolated let disconnectStarts: AsyncStream<Void>
    private let disconnectStartsContinuation: AsyncStream<Void>.Continuation
    private let tv: PairedSamsungTV
    private let failsCommands: Bool
    private var hasConnected = false
    private var disconnectContinuations: [UUID: ParkedTestContinuation<Void, Never>] = [:]
    private(set) var cancelledDisconnectCount = 0 { didSet { changes.notify() } }

    init(tv: PairedSamsungTV, failsCommands: Bool = false) {
        self.tv = tv
        self.failsCommands = failsCommands
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        disconnectStarts = stream
        disconnectStartsContinuation = continuation
    }

    func connect(
        addressText: String,
        onWaitingForApproval: @escaping @Sendable @MainActor () async -> Void
    ) async throws -> PairedSamsungTV {
        hasConnected = true
        return tv
    }

    func send(_ command: RemoteCommand) async throws {
        if failsCommands {
            throw SamsungConnectionError.notConnected
        }
    }

    func forget(addressText: String) async throws {}

    func disconnect() async {
        guard hasConnected else { return }
        hasConnected = false
        let id = UUID()
        let owner = self
        await withTaskCancellationHandler {
            await withParkedTestContinuation { continuation in
                disconnectContinuations[id] = continuation
                disconnectStartsContinuation.yield()
            }
        } onCancel: {
            Task {
                await owner.cancelDisconnect(id)
            }
        }
    }

    private func cancelDisconnect(_ id: UUID) {
        guard let continuation = disconnectContinuations.removeValue(forKey: id) else { return }
        cancelledDisconnectCount += 1
        continuation.resume()
    }
}

private actor ControlledStateProjectionGate {
    nonisolated let connectedProjections: AsyncStream<Void>
    private let connectedProjectionsContinuation: AsyncStream<Void>.Continuation
    private var connectedProjectionContinuation: ParkedTestContinuation<Void, Never>?

    init() {
        (connectedProjections, connectedProjectionsContinuation) = AsyncStream.makeStream()
    }

    func waitBeforeProjection(of state: RemoteSessionState) async {
        guard case .connected = state else { return }
        await withParkedTestContinuation { continuation in
            connectedProjectionContinuation = continuation
            connectedProjectionsContinuation.yield()
        }
    }

    func releaseConnectedProjection() {
        connectedProjectionContinuation?.resume()
        connectedProjectionContinuation = nil
    }
}

actor ManualRemoteSessionClock: RemoteSessionClock {
    nonisolated let changes = TestStateSignal()

    private struct Sleeper {
        let id: UUID
        let duration: Duration
        let continuation: ParkedTestContinuation<Void, Error>
        let cancellation: ManualClockCancellationFlag
    }

    private var sleepers: [Sleeper] = [] { didSet { changes.notify() } }
    private let beforeCancellationCleanup: @Sendable () async -> Void

    init(
        beforeCancellationCleanup: @escaping @Sendable () async -> Void = {}
    ) {
        self.beforeCancellationCleanup = beforeCancellationCleanup
    }

    var pendingSleeps: [Duration] {
        sleepers.filter { !$0.cancellation.isCancelled }.map(\.duration)
    }

    func sleep(for duration: Duration) async throws {
        let id = UUID()
        let cancellation = ManualClockCancellationFlag()
        let beforeCancellationCleanup = beforeCancellationCleanup
        let changes = changes
        try await withTaskCancellationHandler {
            try await withParkedTestThrowingContinuation {
                (continuation: ParkedTestContinuation<Void, Error>) in
                if Task.isCancelled || cancellation.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else {
                    sleepers.append(
                        Sleeper(
                            id: id, duration: duration, continuation: continuation,
                            cancellation: cancellation))
                }
            }
        } onCancel: { [weak self] in
            // A cancellation-handler Task can be queued behind a test's next
            // clock advance. Hide the cancelled deadline synchronously first.
            cancellation.cancel()
            changes.notify()
            Task {
                await beforeCancellationCleanup()
                await self?.cancel(id)
            }
        }
    }

    func resumeFirst(matching duration: Duration) -> Bool {
        guard
            let index = sleepers.firstIndex(where: {
                $0.duration == duration && !$0.cancellation.isCancelled
            })
        else { return false }
        let sleeper = sleepers.remove(at: index)
        sleeper.continuation.resume()
        return true
    }

    private func cancel(_ id: UUID) {
        guard let index = sleepers.firstIndex(where: { $0.id == id }) else { return }
        let sleeper = sleepers.remove(at: index)
        sleeper.continuation.resume(throwing: CancellationError())
    }
}

private final class ManualClockCancellationFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }
}

private actor ManualClockCleanupBarrier {
    private var isReleased = false
    private var continuation: ParkedTestContinuation<Void, Never>?

    func wait() async {
        guard !isReleased else { return }
        await withParkedTestContinuation { continuation = $0 }
    }

    func release() {
        isReleased = true
        continuation?.resume()
        continuation = nil
    }
}

private func testTV(
    address: String,
    reportedDeviceID: String,
    model: String
) throws -> PairedSamsungTV {
    PairedSamsungTV(
        reportedDeviceID: reportedDeviceID,
        address: try PrivateIPv4Address(address),
        modelName: model,
        firmwareVersion: "1001.2"
    )
}

private func documentationTV(address: String, reportedDeviceID: String) throws -> PairedSamsungTV {
    PairedSamsungTV(
        reportedDeviceID: reportedDeviceID,
        address: try PrivateIPv4Address(documentationAddressForTesting: address),
        modelName: "Synthetic Model",
        firmwareVersion: nil
    )
}

private func testConfiguration(
    connectionTimeout: Duration = .seconds(10),
    pairingTimeout: Duration = .seconds(60),
    commandTimeout: Duration = .seconds(2),
    disconnectTimeout: Duration = .seconds(1),
    pairingRemovalTimeout: Duration = .seconds(3),
    reconnectDelays: [Duration],
    repeatsLastReconnectDelay: Bool = false,
    healthCheckInterval: Duration? = nil,
    healthCheckTimeout: Duration = .seconds(1),
    healthCheckRetryDelay: Duration = .seconds(1),
    healthFailureThreshold: Int = 2,
    networkLossGracePeriod: Duration = .seconds(1)
) -> RemoteSessionConfiguration {
    RemoteSessionConfiguration(
        connectionTimeout: connectionTimeout,
        pairingTimeout: pairingTimeout,
        commandTimeout: commandTimeout,
        disconnectTimeout: disconnectTimeout,
        pairingRemovalTimeout: pairingRemovalTimeout,
        reconnectDelays: reconnectDelays,
        repeatsLastReconnectDelay: repeatsLastReconnectDelay,
        healthCheckInterval: healthCheckInterval,
        healthCheckTimeout: healthCheckTimeout,
        healthCheckRetryDelay: healthCheckRetryDelay,
        healthFailureThreshold: healthFailureThreshold,
        networkLossGracePeriod: networkLossGracePeriod
    )
}

private func resume(clock: ManualRemoteSessionClock, duration: Duration) async throws {
    try await clock.changes.wait { await clock.resumeFirst(matching: duration) }
}

private func waitForState(_ session: RemoteSessionController, _ expected: RemoteSessionState) async throws {
    for await state in await session.states() {
        try Task.checkCancellation()
        if state == expected { return }
    }
    throw CancellationError()
}

extension SamsungPingProbeHarness {
    fileprivate func waitForCallback() async throws {
        if hasPendingCallback { return }
        for await _ in callbackInstalled {
            try Task.checkCancellation()
            if hasPendingCallback { return }
        }
        throw CancellationError()
    }
}

private func waitForWriteScope(_ session: RemoteSessionController) async throws {
    for await update in await session.stateUpdates() {
        try Task.checkCancellation()
        if update.writeScope != nil { return }
    }
    throw CancellationError()
}

private actor RejectingSonyPairingContextFixture: RemoteSessionDriving {
    nonisolated var brand: TVBrand { .sony }
    func connect(
        to target: TVConnectionTarget,
        onWaitingForApproval: @escaping @Sendable @MainActor () async -> Void
    ) async throws -> ConnectedTV {
        throw SonyPairingCoordinatorError.pairingRejected
    }
    func connect(
        addressText: String,
        onWaitingForApproval: @escaping @Sendable @MainActor () async -> Void
    ) async throws -> ConnectedTV {
        throw SonyPairingCoordinatorError.pairingRejected
    }
    func send(_ command: RemoteCommand) {}
    func forget(addressText: String) {}
    func disconnect() {}
}

private actor ObservedPowerFixture: RemoteSessionDriving {
    private let television: ConnectedTV
    private let broadcaster = TVSessionObservationBroadcaster()
    private var sendError: TVDriverError?
    init(television: ConnectedTV, sendError: TVDriverError? = nil) {
        self.television = television
        self.sendError = sendError
    }
    func connect(addressText: String, onWaitingForApproval: @escaping @Sendable @MainActor () async -> Void)
        async throws -> ConnectedTV
    {
        await broadcaster.reset()
        return television
    }
    func observations() async -> AsyncStream<TVSessionObservation> { await broadcaster.stream() }
    func sessionObservation() async throws -> TVSessionObservation? { await broadcaster.snapshot() }
    func publish(power: TVPowerState, identity: String) async {
        await broadcaster.publish(TVSessionObservation(stableDeviceKey: identity, powerState: power))
    }
    func send(_ command: RemoteCommand) throws {
        if let sendError {
            self.sendError = nil
            throw sendError
        }
    }
    func forget(addressText: String) {}
    func disconnect() async { await broadcaster.reset() }
}

private func makeTestSession(
    driver: any RemoteSessionDriving,
    clock: any RemoteSessionClock = ManualRemoteSessionClock(),
    configuration: RemoteSessionConfiguration = .production,
    initialState: RemoteSessionState = .idle,
    commandNow: (@Sendable () -> ContinuousClock.Instant)? = nil,
    onWriteEnqueued: (@Sendable () -> Void)? = nil
) -> RemoteSessionController {
    let fixedInputTime = ContinuousClock.now
    let session = RemoteSessionController(
        driver: driver, clock: clock, configuration: configuration, initialState: initialState,
        commandNow: commandNow ?? { fixedInputTime }, onWriteEnqueued: onWriteEnqueued)
    DeterministicTestResources.onDisconnect { await session.disconnect() }
    return session
}
