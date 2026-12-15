import Foundation
import Testing

@testable import HafaRemote

struct SamsungProtocolCodecTests {
    @Test("An unauthorized Samsung frame closes liveness and rejects the pending app query")
    func unauthorizedReaderEventEndsSession() async throws {
        let liveness = TVPeerLiveness { _ in }
        let query = SamsungAppListQuery()
        let (write, didWrite) = AsyncStream<Void>.makeStream()
        let pending = Task {
            try await query.query(timeout: .seconds(30)) { start in
                try start()
                didWrite.yield()
                didWrite.finish()
            }
        }
        var writes = write.makeAsyncIterator()
        _ = await writes.next()
        let frame = AuthorizationRevocationFrame()
        await SamsungCommandTransport.readEvents(liveness: liveness, query: query) {
            try await frame.receive()
        }
        #expect(liveness.isClosed)
        #expect(liveness.lastPeerResponse.sequence == 0)
        await #expect(throws: SamsungConnectionError.denied) { try await pending.value }
    }

    @Test("Samsung app socket write failures retain typed reconnect behavior")
    func appWriteFailureRecovers() async {
        await #expect(throws: SamsungConnectionError.unavailable) {
            try await SamsungCommandTransport.performSocketWrite { throw URLError(.networkConnectionLost) }
        }
        await #expect(throws: CancellationError.self) {
            try await SamsungCommandTransport.performSocketWrite { throw CancellationError() }
        }
    }

    @Test("A successful Samsung socket catalog remains usable for launch after query timeout")
    func cachedCatalogSurvivesTimeout() async throws {
        let query = SamsungAppListQuery()
        let original = try TVAppShortcut(
            name: "Synthetic App A", target: .samsung(appID: "synthetic-a", deepLink: true))
        let late = try TVAppShortcut(
            name: "Synthetic App B", target: .samsung(appID: "synthetic-b", deepLink: false))
        _ = try await query.query(send: {
            try $0()
            await query.receive(.success([original]))
        })
        await #expect(throws: TVConvenienceError.timedOut) {
            try await query.query(timeout: .milliseconds(1), send: { try $0() })
        }
        await query.receive(.success([late]))
        do {
            let catalog = try await query.catalogForLaunch(send: { _ in
                Issue.record("A cached launch must not reopen an uncorrelated timed-out query")
            })
            #expect(catalog == [original])
            _ = try SamsungAppCodec.launch(original)
        } catch {
            Issue.record("A prior successful socket catalog must remain usable")
        }
        await #expect(throws: TVConvenienceError.unavailable) {
            try await query.query(send: { try $0() })
        }
        await query.reset()
        let refreshed = try await query.catalogForLaunch(send: {
            try $0()
            await query.receive(.success([late]))
        })
        #expect(refreshed == [late])
        #expect(!refreshed.contains(original))
    }

    @Test("A new Samsung socket cannot inherit or be completed by an old catalog response")
    func catalogGenerationIsolation() async throws {
        let old = SamsungAppListQuery()
        let original = try TVAppShortcut(
            name: "Synthetic Old", target: .samsung(appID: "synthetic-old", deepLink: true))
        let current = try TVAppShortcut(
            name: "Synthetic Current", target: .samsung(appID: "synthetic-current", deepLink: true))
        _ = try await old.query(send: {
            try $0()
            await old.receive(.success([original]))
        })
        let replacement = SamsungAppListQuery()
        let result = try await replacement.catalogForLaunch(send: { start in
            try start()
            await old.receive(.success([original]))
            await replacement.receive(.success([current]))
        })
        #expect(result == [current])
    }

    @Test("Samsung PowerState is explicit and unknown when missing or unrecognized")
    func readsReportedSamsungPowerState() throws {
        for (value, expected) in [
            ("on", TVPowerState.on), ("standby", .standby), ("off", .standby), ("unknown", .unknown),
        ] {
            let object: [String: Any] = [
                "device": ["id": "synthetic-tv", "modelName": "SYNTHETIC_MODEL", "PowerState": value]
            ]
            let info = try SamsungDeviceInfoParser.parse(JSONSerialization.data(withJSONObject: object))
            #expect(info.powerState == expected)
        }
        let absent = Data(#"{"device":{"id":"synthetic-tv","modelName":"SYNTHETIC_MODEL"}}"#.utf8)
        #expect(try SamsungDeviceInfoParser.parse(absent).powerState == .unknown)
        let malformed = Data(
            #"{"device":{"id":"synthetic-tv","modelName":"SYNTHETIC_MODEL","PowerState":1}}"#.utf8)
        #expect(try SamsungDeviceInfoParser.parse(malformed).powerState == .unknown)
    }

    @Test("Text input validates length and redacts its description")
    func validatesAndRedactsTextInput() throws {
        let secret = "synthetic private search"
        let input = try RemoteTextInput(secret)

        #expect(input.value == secret)
        #expect(!String(describing: input).contains(secret))
        #expect(throws: RemoteTextInputError.invalidText) {
            try RemoteTextInput("")
        }
        #expect(throws: RemoteTextInputError.invalidText) {
            try RemoteTextInput(String(repeating: "a", count: 257))
        }
        #expect(throws: RemoteTextInputError.invalidText) {
            try RemoteTextInput("unsafe\ntext")
        }
    }

    @Test("Text input is base64 encoded and ends as one serialized IME transaction")
    func encodesTextInputTransaction() throws {
        let input = try RemoteTextInput("Håfa 🌴")
        let messages = try SamsungProtocolCodec.textMessages(for: input)

        #expect(messages.count == 2)
        let objects = try messages.map { message -> [String: Any] in
            guard case .string(let text) = message else {
                throw SamsungProtocolError.invalidCommandEncoding
            }
            return try #require(
                JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
            )
        }
        let inputParams = try #require(objects[0]["params"] as? [String: String])
        let endParams = try #require(objects[1]["params"] as? [String: String])

        #expect(objects[0]["method"] as? String == "ms.remote.control")
        #expect(inputParams["Cmd"] == Data(input.value.utf8).base64EncodedString())
        #expect(inputParams["DataOfCmd"] == "base64")
        #expect(inputParams["TypeOfRemote"] == "SendInputString")
        #expect(objects[1]["method"] as? String == "ms.remote.control")
        #expect(endParams == ["TypeOfRemote": "SendInputEnd"])
    }

    @Test("Every semantic control maps to exactly one reviewed Samsung key")
    func encodesReviewedCommandAllowlist() throws {
        let mappings: [(RemoteCommand, String)] = [
            (.powerOff, "KEY_POWER"),
            (.up, "KEY_UP"),
            (.down, "KEY_DOWN"),
            (.left, "KEY_LEFT"),
            (.right, "KEY_RIGHT"),
            (.select, "KEY_ENTER"),
            (.home, "KEY_HOME"),
            (.back, "KEY_RETURN"),
            (.play, "KEY_PLAY"),
            (.pause, "KEY_PAUSE"),
            (.rewind, "KEY_REWIND"),
            (.fastForward, "KEY_FF"),
            (.volumeUp, "KEY_VOLUP"),
            (.volumeDown, "KEY_VOLDOWN"),
            (.mute, "KEY_MUTE"),
            (.inputSource, "KEY_SOURCE"),
            (.channelUp, "KEY_CHUP"),
            (.channelDown, "KEY_CHDOWN"),
            (.guide, "KEY_GUIDE"),
            (.digit0, "KEY_0"),
            (.digit1, "KEY_1"),
            (.digit2, "KEY_2"),
            (.digit3, "KEY_3"),
            (.digit4, "KEY_4"),
            (.digit5, "KEY_5"),
            (.digit6, "KEY_6"),
            (.digit7, "KEY_7"),
            (.digit8, "KEY_8"),
            (.digit9, "KEY_9"),
        ]

        #expect(mappings.map(\.0) == RemoteCommand.allCases.filter { $0 != .powerOn })
        #expect(Set(mappings.map(\.1)).count == mappings.count)
        let repeatable: Set<RemoteCommand> = [
            .up, .down, .left, .right, .volumeUp, .volumeDown, .channelUp, .channelDown,
        ]
        for command in RemoteCommand.allCases {
            #expect(command.supportsRepeat == repeatable.contains(command))
        }
        #expect(throws: SamsungProtocolError.unsupportedCommand) {
            try SamsungProtocolCodec.remoteMessage(for: .powerOn)
        }

        for (command, expectedKey) in mappings {
            let message = try SamsungProtocolCodec.remoteMessage(for: command)
            guard case .string(let text) = message else {
                Issue.record("Expected a text WebSocket message")
                continue
            }

            let object = try #require(
                JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
            )
            let params = try #require(object["params"] as? [String: String])

            #expect(object["method"] as? String == "ms.remote.control")
            #expect(params["Cmd"] == "Click")
            #expect(params["DataOfCmd"] == expectedKey)
            #expect(params["Option"] == "false")
            #expect(params["TypeOfRemote"] == "SendRemoteKey")
        }
    }

    @Test("Connect event returns only the pairing token")
    func decodesConnectEvent() throws {
        let message = URLSessionWebSocketTask.Message.string(
            #"{"event":"ms.channel.connect","data":{"token":"synthetic-token","id":"discard-me"}}"#
        )

        #expect(try SamsungProtocolCodec.event(from: message) == .connected(token: "synthetic-token"))
    }

    @Test(
        "Connect event without a usable token decodes as a nil token",
        arguments: [
            #"{"event":"ms.channel.connect","data":{}}"#,
            #"{"event":"ms.channel.connect","data":"opaque"}"#,
            #"{"event":"ms.channel.connect"}"#,
        ]
    )
    func decodesConnectEventWithoutToken(_ payload: String) throws {
        let message = URLSessionWebSocketTask.Message.string(payload)
        #expect(try SamsungProtocolCodec.event(from: message) == .connected(token: nil))
    }

    @Test("Device information redirects are rejected")
    func rejectsDeviceInfoRedirects() async throws {
        let delegate = SamsungRedirectRejectingDelegate()
        let session = URLSession(configuration: .ephemeral)
        let originalURL = try #require(URL(string: "http://192.168.10.20:8001/api/v2/"))
        let task = session.dataTask(with: originalURL)
        let response = try #require(
            HTTPURLResponse(
                url: originalURL,
                statusCode: 302,
                httpVersion: "HTTP/1.1",
                headerFields: ["Location": "https://example.invalid/outside"]
            )
        )
        let redirectedRequest = URLRequest(
            url: try #require(URL(string: "https://example.invalid/outside"))
        )

        let followedRequest = await withCheckedContinuation { continuation in
            delegate.urlSession(
                session,
                task: task,
                willPerformHTTPRedirection: response,
                newRequest: redirectedRequest
            ) { request in
                continuation.resume(returning: request)
            }
        }

        #expect(followedRequest == nil)
        session.invalidateAndCancel()
    }

    @Test("Unauthorized event is explicit")
    func decodesUnauthorizedEvent() throws {
        let message = URLSessionWebSocketTask.Message.string(
            #"{"event":"ms.channel.unauthorized","data":{}}"#
        )

        #expect(try SamsungProtocolCodec.event(from: message) == .unauthorized)
    }

    @Test(
        "Unrelated events ignore any data shape",
        arguments: [
            #"{"event":"ms.channel.clientConnect","data":"opaque"}"#,
            #"{"event":"ms.channel.clientDisconnect","data":[1,2,3]}"#,
        ]
    )
    func ignoresUnrelatedEventData(_ payload: String) throws {
        let message = URLSessionWebSocketTask.Message.string(payload)
        #expect(try SamsungProtocolCodec.event(from: message) == .ignored)
    }

    @Test("An event name is required")
    func rejectsMissingEventName() {
        let message = URLSessionWebSocketTask.Message.string(#"{"data":"opaque"}"#)
        #expect(throws: SamsungProtocolError.invalidEvent) {
            try SamsungProtocolCodec.event(from: message)
        }
    }

    @Test("Secure endpoint carries the encoded app name and optional token")
    func buildsSecureEndpoint() throws {
        let address = try PrivateIPv4Address("192.168.10.20")
        let url = try SamsungWebSocketURLBuilder.url(address: address, token: "synthetic-token")
        let components = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
        let query = Dictionary(
            uniqueKeysWithValues: components.queryItems?.compactMap { item in
                item.value.map { (item.name, $0) }
            } ?? [])

        #expect(components.scheme == "wss")
        #expect(components.port == 8002)
        #expect(components.path == "/api/v2/channels/samsung.remote.control")
        #expect(query["name"] == Data("Hafa Remote".utf8).base64EncodedString())
        #expect(query["token"] == "synthetic-token")
    }

    @Test("First-pairing endpoint omits the token")
    func buildsFirstPairingEndpoint() throws {
        let address = try PrivateIPv4Address("192.168.10.20")
        let url = try SamsungWebSocketURLBuilder.url(address: address, token: nil)
        let components = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
        let query = Dictionary(
            uniqueKeysWithValues: components.queryItems?.compactMap { item in
                item.value.map { (item.name, $0) }
            } ?? [])

        #expect(query["name"] == Data("Hafa Remote".utf8).base64EncodedString())
        #expect(query["token"] == nil)
    }

    @Test("Samsung device-info requests bypass a cached response at a reused address")
    func fetchesDeviceInfoWithoutLocalCache() async throws {
        let address = try PrivateIPv4Address(documentationAddressForTesting: "192.0.2.49")
        let url = try #require(URL(string: "http://\(address.rawValue):8001/api/v2/"))
        let cache = URLCache(memoryCapacity: 65_536, diskCapacity: 0, diskPath: nil)
        let response = try #require(
            HTTPURLResponse(
                url: url, statusCode: 200, httpVersion: nil,
                headerFields: ["Cache-Control": "max-age=3600", "Content-Type": "application/json"]))
        let cachedRequest = URLRequest(url: url)
        let staleData = Data(#"{"device":{"id":"synthetic-old-tv","modelName":"Synthetic Model"}}"#.utf8)
        cache.storeCachedResponse(
            CachedURLResponse(response: response, data: staleData, storagePolicy: .allowedInMemoryOnly),
            for: cachedRequest)
        try #require(cache.cachedResponse(for: cachedRequest)?.data == staleData)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = cache
        configuration.protocolClasses = [SamsungDeviceInfoFreshResponseProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }

        let result = try await SamsungDeviceInfoClient(session: session).fetchDeviceInfo(at: address)

        #expect(result.reportedDeviceID == "synthetic-current-tv")
    }

    @Test("Device parser retains only the reviewed capability fields")
    func parsesSafeDeviceInfo() throws {
        let response = Data(
            #"{"device":{"id":" synthetic-device-id ","modelName":" TEST_MODEL_2021 ","firmwareVersion":" 1001.2 ","TokenAuthSupport":"true","wifiMac":"00:00:00:00:00:00","ssid":"synthetic-network"}}"#
                .utf8
        )

        let info = try SamsungDeviceInfoParser.parse(response)

        #expect(
            info
                == SamsungDeviceInfo(
                    reportedDeviceID: "synthetic-device-id",
                    modelName: "TEST_MODEL_2021",
                    firmwareVersion: "1001.2",
                    supportsTokenAuthentication: true
                )
        )
    }

    @Test("Device parser falls back to the Samsung DUID")
    func parsesDeviceInfoDUIDFallback() throws {
        let response = Data(
            #"{"device":{"id":"   ","duid":" synthetic-duid ","modelName":"TEST_MODEL_2021","TokenAuthSupport":"true"}}"#
                .utf8
        )

        let info = try SamsungDeviceInfoParser.parse(response)

        #expect(info.reportedDeviceID == "synthetic-duid")
    }

    @Test("Device parser captures a valid wireless MAC for later wake")
    func parsesWirelessWakeAddress() throws {
        let response = Data(
            #"{"device":{"id":"synthetic-device-id","modelName":"TEST_MODEL_2021","TokenAuthSupport":"true","networkType":"wireless","wifiMac":"02:00:5e:10:00:01"}}"#
                .utf8
        )

        let info = try SamsungDeviceInfoParser.parse(response)

        #expect(info.macAddress?.persistedValue == "02:00:5E:10:00:01")
        #expect(info.networkConnection == .wireless)
    }

    @Test("Device parser does not use the Wi-Fi MAC when the TV reports a wired connection")
    func ignoresWirelessAddressForWiredTV() throws {
        let response = Data(
            #"{"device":{"id":"synthetic-device-id","modelName":"TEST_MODEL_2021","TokenAuthSupport":"true","networkType":"wired","wifiMac":"02:00:5e:10:00:01"}}"#
                .utf8
        )

        let info = try SamsungDeviceInfoParser.parse(response)

        #expect(info.macAddress == nil)
        #expect(info.networkConnection == .wired)
    }

    @Test("Device parser requires an explicit wireless connection before using a wake MAC")
    func ignoresWirelessAddressWhenNetworkTypeIsUnavailable() throws {
        let response = Data(
            #"{"device":{"id":"synthetic-device-id","modelName":"TEST_MODEL_2021","TokenAuthSupport":"true","wifiMac":"02:00:5e:10:00:01"}}"#
                .utf8
        )

        let info = try SamsungDeviceInfoParser.parse(response)

        #expect(info.macAddress == nil)
        #expect(info.networkConnection == .unavailable)
    }

    @Test("Device parser rejects responses without a stable identifier")
    func rejectsMissingDeviceIdentifiers() {
        let responses = [
            Data(#"{"device":{"modelName":"TEST_MODEL_2021","TokenAuthSupport":"true"}}"#.utf8),
            Data(
                #"{"device":{"id":" ","duid":"  ","modelName":"TEST_MODEL_2021","TokenAuthSupport":"true"}}"#
                    .utf8
            ),
        ]

        for response in responses {
            #expect(throws: SamsungDeviceInfoError.invalidResponse) {
                try SamsungDeviceInfoParser.parse(response)
            }
        }
    }

    @Test("Pairing credentials reject control characters and malformed pins")
    func validatesCredentialShape() {
        #expect(throws: SamsungPairingCredentialError.invalidToken) {
            try SamsungPairingCredential(
                token: "unsafe\ntoken",
                certificateSHA256: Data(repeating: 1, count: 32)
            )
        }
        #expect(throws: SamsungPairingCredentialError.invalidCertificateFingerprint) {
            try SamsungPairingCredential(
                token: "synthetic-token",
                certificateSHA256: Data(repeating: 1, count: 31)
            )
        }
    }

    @Test("Decoded Keychain credentials pass through the same validation")
    func validatesDecodedCredentials() throws {
        let malformed = Data(
            """
            {"token":"","certificateSHA256":"\(Data(repeating: 1, count: 32).base64EncodedString())"}
            """.utf8
        )

        #expect(throws: SamsungPairingCredentialError.invalidToken) {
            try JSONDecoder().decode(SamsungPairingCredential.self, from: malformed)
        }
    }

    @Test("String descriptions never expose pairing material")
    func redactsCredentialDescription() throws {
        let token = "synthetic-secret-token"
        let fingerprint = Data(repeating: 12, count: 32)
        let credential = try SamsungPairingCredential(
            token: token,
            certificateSHA256: fingerprint
        )
        let description = String(describing: credential)

        #expect(!description.contains(token))
        #expect(!description.contains(fingerprint.base64EncodedString()))
    }
}

private final class SamsungDeviceInfoFreshResponseProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard request.cachePolicy == .reloadIgnoringLocalCacheData, let url = request.url,
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.resourceUnavailable))
            return
        }
        let data = Data(#"{"device":{"id":"synthetic-current-tv","modelName":"Synthetic Model"}}"#.utf8)
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

struct SamsungConnectionAttemptTrackerTests {
    @Test("A superseded attempt cannot invalidate the current connection")
    func cleanupIsAttemptScoped() {
        var tracker = SamsungConnectionAttemptTracker()
        let first = SamsungConnectionAttemptID()
        let second = SamsungConnectionAttemptID()
        tracker.begin(first)
        tracker.begin(second)

        let supersededCleanupClosedConnection = tracker.finishIfCurrent(first)
        #expect(!supersededCleanupClosedConnection)
        #expect(tracker.isCurrent(second))
        let currentCleanupClosedConnection = tracker.finishIfCurrent(second)
        #expect(currentCleanupClosedConnection)
        #expect(!tracker.isCurrent(second))
    }
}

struct SamsungCommandSerializerTests {
    @Test("Concurrent commands execute in arrival order without overlap")
    func serializesCommands() async throws {
        let serializer = SamsungCommandSerializer()
        let recorder = CommandOrderRecorder()
        let (firstStarted, firstStartedContinuation) = AsyncStream<Void>.makeStream()
        let (releaseFirst, releaseFirstContinuation) = AsyncStream<Void>.makeStream()
        let (secondAttempted, secondAttemptedContinuation) = AsyncStream<Void>.makeStream()

        let first = Task {
            try await serializer.perform {
                await recorder.append("first-start")
                firstStartedContinuation.yield()
                var releases = releaseFirst.makeAsyncIterator()
                _ = await releases.next()
                await recorder.append("first-end")
            }
        }
        var starts = firstStarted.makeAsyncIterator()
        _ = await starts.next()

        let second = Task {
            secondAttemptedContinuation.yield()
            try await serializer.perform {
                await recorder.append("second")
            }
        }
        var attempts = secondAttempted.makeAsyncIterator()
        _ = await attempts.next()
        await Task.yield()
        #expect(await recorder.values == ["first-start"])
        releaseFirstContinuation.yield()

        try await first.value
        try await second.value
        #expect(await recorder.values == ["first-start", "first-end", "second"])
        firstStartedContinuation.finish()
        releaseFirstContinuation.finish()
        secondAttemptedContinuation.finish()
    }

    @Test("A cancelled queued command is removed before execution")
    func removesCancelledWaiter() async throws {
        let serializer = SamsungCommandSerializer()
        let recorder = CommandOrderRecorder()
        let (firstStarted, firstStartedContinuation) = AsyncStream<Void>.makeStream()
        let (releaseFirst, releaseFirstContinuation) = AsyncStream<Void>.makeStream()
        let (secondAttempted, secondAttemptedContinuation) = AsyncStream<Void>.makeStream()

        let first = Task {
            try await serializer.perform {
                await recorder.append("first-start")
                firstStartedContinuation.yield()
                var releases = releaseFirst.makeAsyncIterator()
                _ = await releases.next()
                await recorder.append("first-end")
            }
        }
        var starts = firstStarted.makeAsyncIterator()
        _ = await starts.next()

        let cancelled = Task {
            secondAttemptedContinuation.yield()
            try await serializer.perform {
                await recorder.append("cancelled-command")
            }
        }
        var attempts = secondAttempted.makeAsyncIterator()
        _ = await attempts.next()
        await Task.yield()
        cancelled.cancel()

        await #expect(throws: CancellationError.self) {
            try await cancelled.value
        }
        #expect(await recorder.values == ["first-start"])
        releaseFirstContinuation.yield()
        try await first.value
        #expect(await recorder.values == ["first-start", "first-end"])

        firstStartedContinuation.finish()
        releaseFirstContinuation.finish()
        secondAttemptedContinuation.finish()
    }

    @Test("Cancellation after ownership transfer releases the serializer")
    func releasesTransferredOwnershipOnCancellation() async throws {
        let handoffGate = OwnershipHandoffGate()
        let serializer = SamsungCommandSerializer {
            await handoffGate.pauseSecondOwner()
        }
        let recorder = CommandOrderRecorder()
        let (firstStarted, firstStartedContinuation) = AsyncStream<Void>.makeStream()
        let (releaseFirst, releaseFirstContinuation) = AsyncStream<Void>.makeStream()

        let first = Task {
            try await serializer.perform {
                await recorder.append("first")
                firstStartedContinuation.yield()
                var releases = releaseFirst.makeAsyncIterator()
                _ = await releases.next()
            }
        }
        var starts = firstStarted.makeAsyncIterator()
        _ = await starts.next()

        let cancelled = Task {
            try await serializer.perform {
                await recorder.append("cancelled-command")
            }
        }
        releaseFirstContinuation.yield()
        var handoffs = handoffGate.secondOwnerAcquired.makeAsyncIterator()
        _ = await handoffs.next()
        cancelled.cancel()
        await handoffGate.releaseSecondOwner()

        try await first.value
        await #expect(throws: CancellationError.self) {
            try await cancelled.value
        }
        try await serializer.perform {
            await recorder.append("third")
        }
        #expect(await recorder.values == ["first", "third"])

        firstStartedContinuation.finish()
        releaseFirstContinuation.finish()
    }
}

struct SamsungPingProbeTests {
    @Test("The Samsung transport rejects the old generation while a current socket is installed")
    func transportRejectsStaleGeneration() async throws {
        let old = TVPeerLiveness { _ in }
        let current = TVPeerLiveness { _ in }
        let url = try #require(URL(string: "wss://192.0.2.62:8002"))
        let transport = SamsungCommandTransport()
        let oldSession = URLSession(configuration: .ephemeral)
        await transport.installSocket(oldSession.webSocketTask(with: url), in: oldSession, liveness: old)
        #expect(await transport.peerLiveness() === old)
        await transport.disconnect()
        #expect(old.isClosed)

        let currentSession = URLSession(configuration: .ephemeral)
        await transport.installSocket(
            currentSession.webSocketTask(with: url), in: currentSession, liveness: current)
        #expect(await transport.peerLiveness() === current)

        // Cancellation distinguishes the current generation without sending a ping on the suspended task.
        let check = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            await #expect(throws: SamsungConnectionError.notConnected) {
                try await transport.checkConnection(generation: old.generation)
            }
            await #expect(throws: CancellationError.self) {
                try await transport.checkConnection(generation: current.generation)
            }
        }
        await check.value
        #expect(!current.isClosed)
        #expect(current.lastPeerResponse.sequence == 0)
        await transport.disconnect()
    }

    @Test("The transport converts a pong error to unavailable")
    func transportConvertsPongError() async {
        await #expect(throws: SamsungConnectionError.unavailable) {
            try await SamsungCommandTransport.runHealthProbe {
                throw SyntheticSamsungPingError.failed
            }
        }
    }

    @Test("The transport preserves a terminal close when ping fails")
    func transportPreservesTerminalClose() async {
        await #expect(throws: SamsungConnectionError.notConnected) {
            try await SamsungCommandTransport.runHealthProbe(
                isTerminallyClosed: { true },
                { throw SyntheticSamsungPingError.failed }
            )
        }
    }

    @Test("Cancellation wins when a terminal close races a ping error")
    func cancellationWinsOverTerminalClose() async {
        let (started, startedContinuation) = AsyncStream<Void>.makeStream()
        let (release, releaseContinuation) = AsyncStream<Void>.makeStream()
        let probe = Task {
            try await SamsungCommandTransport.runHealthProbe(
                isTerminallyClosed: { true },
                {
                    startedContinuation.yield()
                    var releases = release.makeAsyncIterator()
                    _ = await releases.next()
                    throw SyntheticSamsungPingError.failed
                }
            )
        }
        var starts = started.makeAsyncIterator()
        _ = await starts.next()

        probe.cancel()
        releaseContinuation.yield()

        await #expect(throws: CancellationError.self) {
            try await probe.value
        }
        startedContinuation.finish()
        releaseContinuation.finish()
    }

    @Test("A pong completes the health probe")
    func pongCompletesProbe() async throws {
        let harness = SamsungPingProbeHarness()
        let probe = Task {
            try await SamsungPingProbe.run { callback in
                harness.install(callback)
            }
        }
        await waitForPingInstallation(harness)

        harness.complete(error: nil)

        try await probe.value
    }

    @Test("Cancellation releases a health probe before a late pong")
    func cancellationWinsOverLatePong() async {
        let harness = SamsungPingProbeHarness()
        let probe = Task {
            try await SamsungPingProbe.run { callback in
                harness.install(callback)
            }
        }
        await waitForPingInstallation(harness)

        probe.cancel()

        await #expect(throws: CancellationError.self) {
            try await probe.value
        }
        harness.complete(error: nil)
    }

    @Test("Cancellation before send suppresses the WebSocket ping")
    func cancellationBeforeSendSuppressesPing() async {
        let gate = SamsungPingCancellationGate()
        let probe = Task {
            try await SamsungPingProbe.run(
                beforeSending: { gate.waitBeforeSending() },
                sendPing: { _ in gate.recordPing() }
            )
        }
        await waitForPingGate(gate)

        probe.cancel()
        gate.release()

        await #expect(throws: CancellationError.self) {
            try await probe.value
        }
        #expect(gate.pingCount == 0)
    }
}

private enum SyntheticSamsungPingError: Error {
    case failed
}

struct SamsungTrustPolicyTests {
    @Test(
        "Samsung WebSocket delegate closure and completion both signal terminal liveness",
        arguments: [true, false])
    func trustDelegateReportsSocketClosure(closeFrame: Bool) async throws {
        let liveness = TVPeerLiveness { _ in }
        let address = try PrivateIPv4Address(documentationAddressForTesting: "192.0.2.63")
        let delegate = SamsungTrustDelegate(
            address: address, mode: .firstPairingRequiringOnTVApproval, onWebSocketClosed: liveness.close)
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let url = try #require(URL(string: "wss://192.0.2.63:8002"))
        let socket = session.webSocketTask(with: url)
        delegate.urlSession(session, task: session.dataTask(with: url), didCompleteWithError: nil)
        #expect(!liveness.isClosed)

        if closeFrame {
            delegate.urlSession(session, webSocketTask: socket, didCloseWith: .normalClosure, reason: nil)
        } else {
            delegate.urlSession(session, task: socket, didCompleteWithError: URLError(.networkConnectionLost))
        }
        #expect(liveness.isClosed)
        if liveness.isClosed {
            var closes = liveness.closeEvents.makeAsyncIterator()
            let first: Void? = await closes.next()
            let second: Void? = await closes.next()
            #expect(first != nil && second == nil)
        }
    }

    private let firstFingerprint = Data(repeating: 1, count: 32)
    private let otherFingerprint = Data(repeating: 2, count: 32)

    @Test("Trust is restricted to the exact TV endpoint and a presented certificate")
    func rejectsUnscopedOrMissingCertificates() throws {
        let address = try PrivateIPv4Address("192.168.10.20")
        var policy = SamsungTrustPolicy(
            address: address,
            mode: .firstPairingRequiringOnTVApproval
        )

        #expect(
            policy.evaluate(
                host: "192.168.10.21",
                port: 8002,
                presentedFingerprint: firstFingerprint
            ) == .reject(.unexpectedEndpoint)
        )
        #expect(
            policy.evaluate(
                host: address.rawValue,
                port: 8001,
                presentedFingerprint: firstFingerprint
            ) == .reject(.unexpectedEndpoint)
        )
        #expect(
            policy.evaluate(
                host: address.rawValue,
                port: 8002,
                presentedFingerprint: nil
            ) == .reject(.missingCertificate)
        )
    }

    @Test("A first-pairing ceremony rejects a certificate change mid-handshake")
    func pinsFirstPairingCandidate() throws {
        let address = try PrivateIPv4Address("192.168.10.20")
        var policy = SamsungTrustPolicy(
            address: address,
            mode: .firstPairingRequiringOnTVApproval
        )

        #expect(
            policy.evaluate(
                host: address.rawValue,
                port: 8002,
                presentedFingerprint: firstFingerprint
            ) == .accept
        )
        #expect(
            policy.evaluate(
                host: address.rawValue,
                port: 8002,
                presentedFingerprint: otherFingerprint
            ) == .reject(.certificateChanged)
        )
    }

    @Test("Reconnect accepts only the saved certificate fingerprint")
    func enforcesReconnectPin() throws {
        let address = try PrivateIPv4Address("192.168.10.20")
        var mismatchPolicy = SamsungTrustPolicy(
            address: address,
            mode: .reconnect(expectedFingerprint: firstFingerprint)
        )
        #expect(
            mismatchPolicy.evaluate(
                host: address.rawValue,
                port: 8002,
                presentedFingerprint: otherFingerprint
            ) == .reject(.certificateChanged)
        )

        var matchingPolicy = SamsungTrustPolicy(
            address: address,
            mode: .reconnect(expectedFingerprint: firstFingerprint)
        )
        #expect(
            matchingPolicy.evaluate(
                host: address.rawValue,
                port: 8002,
                presentedFingerprint: firstFingerprint
            ) == .accept
        )
    }
}

final class SamsungPingProbeHarness: @unchecked Sendable {
    private let lock = NSLock()
    private var callback: (@Sendable (Error?) -> Void)?
    let callbackInstalled: AsyncStream<Void>
    private let callbackInstalledContinuation: AsyncStream<Void>.Continuation

    init() {
        (callbackInstalled, callbackInstalledContinuation) = AsyncStream.makeStream()
    }

    var hasPendingCallback: Bool { lock.withLock { callback != nil } }

    func install(_ callback: @escaping @Sendable (Error?) -> Void) {
        lock.lock()
        self.callback = callback
        lock.unlock()
        callbackInstalledContinuation.yield()
    }

    func complete(error: Error?) {
        lock.lock()
        let callback = callback
        self.callback = nil
        lock.unlock()
        callback?(error)
    }
}

private final class SamsungPingCancellationGate: @unchecked Sendable {
    private let condition = NSCondition()
    private var isReleased = false
    private var recordedPingCount = 0
    let entered: AsyncStream<Void>
    private let enteredContinuation: AsyncStream<Void>.Continuation

    init() {
        (entered, enteredContinuation) = AsyncStream.makeStream()
    }

    var pingCount: Int {
        condition.lock()
        defer { condition.unlock() }
        return recordedPingCount
    }

    func waitBeforeSending() {
        condition.lock()
        enteredContinuation.yield()
        let deadline = Date().addingTimeInterval(1)
        while !isReleased {
            guard condition.wait(until: deadline) else { break }
        }
        let released = isReleased
        condition.unlock()
        #expect(released, "The pre-ping cancellation gate timed out.")
    }

    func release() {
        condition.lock()
        isReleased = true
        condition.broadcast()
        condition.unlock()
    }

    func recordPing() {
        condition.lock()
        recordedPingCount += 1
        condition.unlock()
    }
}

private func waitForPingInstallation(
    _ harness: SamsungPingProbeHarness,
    sourceLocation: SourceLocation = #_sourceLocation
) async {
    var installations = harness.callbackInstalled.makeAsyncIterator()
    guard await installations.next() != nil else {
        Issue.record("The ping callback stream ended unexpectedly.", sourceLocation: sourceLocation)
        return
    }
}

private func waitForPingGate(
    _ gate: SamsungPingCancellationGate,
    sourceLocation: SourceLocation = #_sourceLocation
) async {
    var entries = gate.entered.makeAsyncIterator()
    guard await entries.next() != nil else {
        Issue.record("The pre-ping gate stream ended unexpectedly.", sourceLocation: sourceLocation)
        return
    }
}

private actor CommandOrderRecorder {
    private(set) var values: [String] = []

    func append(_ value: String) {
        values.append(value)
    }
}

private actor OwnershipHandoffGate {
    nonisolated let secondOwnerAcquired: AsyncStream<Void>
    private let secondOwnerAcquiredContinuation: AsyncStream<Void>.Continuation
    private var secondOwnerContinuation: CheckedContinuation<Void, Never>?
    private var acquisitionCount = 0

    init() {
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        secondOwnerAcquired = stream
        secondOwnerAcquiredContinuation = continuation
    }

    func pauseSecondOwner() async {
        acquisitionCount += 1
        guard acquisitionCount == 2 else { return }
        secondOwnerAcquiredContinuation.yield()
        await withCheckedContinuation { continuation in
            secondOwnerContinuation = continuation
        }
    }

    func releaseSecondOwner() {
        secondOwnerContinuation?.resume()
        secondOwnerContinuation = nil
        secondOwnerAcquiredContinuation.finish()
    }
}

private actor AuthorizationRevocationFrame {
    private var didDeliver = false

    func receive() throws -> URLSessionWebSocketTask.Message {
        guard !didDeliver else { throw URLError(.networkConnectionLost) }
        didDeliver = true
        return .string(#"{"event":"ms.channel.unauthorized","data":{}}"#)
    }
}
