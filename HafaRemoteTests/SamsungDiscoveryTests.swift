import Foundation
import Testing

@testable import HafaRemote

struct SamsungDiscoveryTests {
    @Test("Samsung Bonjour metadata uses the reported device ID, name, and model")
    func parsesBonjourMetadata() throws {
        let txtData = NetService.data(fromTXTRecord: [
            "id": Data("SYNTHETIC-ID".utf8),
            "fn": Data("  Living Room TV  ".utf8),
            "md": Data("Samsung Q70A".utf8),
        ])

        let metadata = try #require(
            SamsungBonjourMetadata(txtRecordData: txtData, serviceName: "Fallback TV")
        )

        #expect(metadata.reportedIdentifier == "synthetic-id")
        #expect(metadata.displayName == "Living Room TV")
        #expect(metadata.advertisedModelName == "Samsung Q70A")
    }

    @MainActor
    @Test(
        "Stale and live advertisements preserve both verified TVs in either order", arguments: [false, true])
    func resolvesSharedAliasInEitherOrder(staleFirst: Bool) async throws {
        let oldAddress = try PrivateIPv4Address(documentationAddressForTesting: "192.0.2.39")
        let newAddress = try PrivateIPv4Address(documentationAddressForTesting: "192.0.2.40")
        let metadata = try #require(
            SamsungBonjourMetadata(
                txtRecordData: NetService.data(fromTXTRecord: [
                    "id": Data("synthetic-tv-a-alias".utf8),
                    "fn": Data("Synthetic TV A".utf8),
                ]),
                serviceName: "Synthetic TV A"
            ))
        let stale = metadata.candidate(
            at: oldAddress,
            deviceInfo: SamsungDeviceInfo(
                reportedDeviceID: "synthetic-tv-b", modelName: "Synthetic Model B", firmwareVersion: nil,
                supportsTokenAuthentication: true, displayName: "Synthetic TV B"))
        let unnamedReplacement = metadata.candidate(
            at: oldAddress,
            deviceInfo: SamsungDeviceInfo(
                reportedDeviceID: "synthetic-tv-b", modelName: "Synthetic Model B", firmwareVersion: nil,
                supportsTokenAuthentication: true))
        let live = metadata.candidate(
            at: newAddress,
            deviceInfo: SamsungDeviceInfo(
                reportedDeviceID: "synthetic-tv-a", modelName: "Synthetic Model A", firmwareVersion: nil,
                supportsTokenAuthentication: true, discoveryDUID: "uuid:SYNTHETIC-TV-A-ALIAS"))
        let backend = ControllableDiscoveryBackend()
        let store = TVDiscoveryStore(backend: backend)
        let lookup = Task {
            await store.findDevice(
                stableDeviceKey: "samsung:synthetic-tv-a-alias", expectedSavedDeviceID: "synthetic-tv-a")
        }
        await backend.waitUntilStarted()
        for candidate in staleFirst ? [stale, live] : [live, stale] {
            backend.emit(.found(candidate))
        }
        backend.emit(.finished)

        #expect(await lookup.value == live.connectionTarget)
        #expect(store.televisions == [live, stale])
        #expect(live.discoveryIdentifier == "synthetic-tv-a-alias")
        #expect(live.displayName == "Synthetic TV A")
        #expect(stale.discoveryIdentifier == nil)
        #expect(stale.displayName == "Synthetic TV B")
        #expect(unnamedReplacement.displayName == TVBrand.samsung.defaultDeviceName)
        #expect(unnamedReplacement.discoveryIdentifier == nil)
        #expect(Set(store.televisions.map(\.id)) == ["samsung:synthetic-tv-a", "samsung:synthetic-tv-b"])
    }

    @MainActor
    @Test("A stale record at a TV's own endpoint keeps that TV's corroborated alias and name")
    func staleRecordKeepsCorroboratedAlias() async throws {
        let address = try PrivateIPv4Address(documentationAddressForTesting: "192.0.2.39")
        let live = DiscoveredTV(
            reportedIdentifier: "synthetic-tv-b-alias", displayName: "Synthetic Bedroom TV",
            modelName: "Synthetic Model", address: address, verifiedDeviceID: "synthetic-tv-b")
        let stale = DiscoveredTV(
            reportedIdentifier: "synthetic-tv-a-alias", displayName: "My TV",
            modelName: "Synthetic Model", address: address, verifiedDeviceID: "synthetic-tv-b",
            includesDiscoveryAlias: false)
        let backend = ControllableDiscoveryBackend(initialEvents: [.found(live), .found(stale)])
        let store = TVDiscoveryStore(backend: backend)
        store.start()
        await backend.waitUntilStarted()
        #expect(store.televisions == [live])
    }

    @MainActor
    @Test("Fresh Samsung endpoint evidence supersedes an occupied address without losing either identity")
    func movesVerifiedTVToAnOccupiedEndpoint() async throws {
        let first = try PrivateIPv4Address(documentationAddressForTesting: "192.0.2.41")
        let occupied = try PrivateIPv4Address(documentationAddressForTesting: "192.0.2.42")
        let newAddress = try PrivateIPv4Address(documentationAddressForTesting: "192.0.2.43")
        func candidate(_ label: String, at address: PrivateIPv4Address) -> DiscoveredTV {
            DiscoveredTV(
                reportedIdentifier: "synthetic-alias-\(label)", displayName: "Synthetic TV \(label)",
                modelName: "Synthetic Model", address: address, verifiedDeviceID: "synthetic-tv-\(label)")
        }
        let originalA = candidate("a", at: occupied)
        let originalB = candidate("b", at: first)
        let movedB = candidate("b", at: occupied)
        let movedA = candidate("a", at: newAddress)
        // Both IDs have been listed, but neither can answer at the occupied
        // address once a later response places a different TV there.
        let backend = ControllableDiscoveryBackend(initialEvents: [
            .found(originalB), .found(originalA), .found(movedB),
        ])
        let store = TVDiscoveryStore(backend: backend)
        let lookup = Task {
            await store.findDevice(
                stableDeviceKey: "samsung:synthetic-alias-a", expectedSavedDeviceID: "synthetic-tv-a")
        }
        await backend.waitUntilStarted()
        #expect(store.televisions == [movedB])

        backend.emit(.found(movedA))
        backend.emit(.finished)
        #expect(await lookup.value == movedA.connectionTarget)
        #expect(store.televisions == [movedA, movedB])
    }

    @MainActor
    @Test(
        "Recovery uses verified identity even when the saved alias changes or a different TV advertises the key",
        arguments: [false, true])
    func findsSavedTVByVerifiedIdentity(useSavedAlias: Bool) async throws {
        let savedIdentity = "synthetic-saved-manual-tv"
        let searchKey = useSavedAlias ? "synthetic-old-alias" : savedIdentity
        let other = DiscoveredTV(
            reportedIdentifier: searchKey, displayName: "Synthetic Other TV",
            modelName: "Synthetic Model",
            address: try PrivateIPv4Address(documentationAddressForTesting: "192.0.2.44"),
            verifiedDeviceID: "synthetic-other-tv"
        )
        let moved = DiscoveredTV(
            reportedIdentifier: "synthetic-new-alias", displayName: "Synthetic Saved TV",
            modelName: "Synthetic Model",
            address: try PrivateIPv4Address(documentationAddressForTesting: "192.0.2.45"),
            verifiedDeviceID: savedIdentity
        )
        let backend = ControllableDiscoveryBackend()
        let store = TVDiscoveryStore(backend: backend)
        let lookup = Task {
            await store.findDevice(
                stableDeviceKey: "samsung:\(searchKey)",
                expectedSavedDeviceID: useSavedAlias ? savedIdentity : nil)
        }
        await backend.waitUntilStarted()
        backend.emit(.found(other))
        backend.emit(.found(moved))
        backend.emit(.finished)

        #expect(await lookup.value == moved.connectionTarget)
    }

    /// Discovery keeps a room-friendly name while merging endpoint advertisements.
    @Test("A discovery target carries its room-friendly TV name into pairing")
    func preservesDiscoveredDisplayName() throws {
        let television = DiscoveredTV(
            reportedIdentifier: "synthetic-tv",
            displayName: "Living Room TV",
            modelName: "Samsung Q70A",
            address: try PrivateIPv4Address("192.168.10.20")
        )

        #expect(television.connectionTarget.suggestedDisplayName == "Living Room TV")
    }

    @Test("Bonjour records without a stable reported device ID are ignored")
    func rejectsBonjourMetadataWithoutIdentity() {
        let txtData = NetService.data(fromTXTRecord: [
            "fn": Data("Unidentified TV".utf8)
        ])

        #expect(SamsungBonjourMetadata(txtRecordData: txtData, serviceName: "TV") == nil)
    }

    @MainActor
    @Test("Discovery deduplicates a TV by reported identity when its address changes")
    func deduplicatesByReportedIdentity() throws {
        let first = DiscoveredTV(
            reportedIdentifier: "same-tv",
            displayName: "Living Room TV",
            modelName: "Samsung Q70A",
            address: try PrivateIPv4Address("192.168.10.20")
        )
        let moved = DiscoveredTV(
            reportedIdentifier: "same-tv",
            displayName: "Living Room TV",
            modelName: "Samsung Q70A",
            address: try PrivateIPv4Address("192.168.10.21")
        )
        let backend = DiscoveryBackendSpy(events: [.found(first), .found(moved), .finished])
        let store = TVDiscoveryStore(backend: backend, searchDuration: .milliseconds(50))

        store.start()

        #expect(store.state == .results)
        #expect(store.televisions == [moved])
        #expect(backend.startCount == 1)
        #expect(backend.stopCount >= 1)
    }

    @MainActor
    @Test("Discovery keeps identical reported identifiers from different brands separate")
    func scopesReportedIdentityByBrand() throws {
        let address = try PrivateIPv4Address("192.168.10.20")
        let samsung = DiscoveredTV(
            brand: .samsung,
            reportedIdentifier: "shared-identifier",
            displayName: "Living Room TV",
            modelName: "Samsung Q70A",
            address: address
        )
        let sony = DiscoveredTV(
            brand: .sony,
            reportedIdentifier: "shared-identifier",
            displayName: "Living Room TV",
            modelName: "Sony Bravia",
            address: address,
            controlPort: 6466
        )
        let backend = DiscoveryBackendSpy(
            events: [.found(sony), .found(samsung), .finished]
        )
        let store = TVDiscoveryStore(backend: backend, searchDuration: .milliseconds(50))

        store.start()

        #expect(store.televisions.count == 2)
        #expect(Set(store.televisions.map(\.id)) == ["samsung:shared-identifier", "sony:shared-identifier"])
        #expect(store.televisions.map(\.brand) == [.samsung, .sony])
        #expect(sony.controlPort == 6466)
    }

    @MainActor
    @Test("Discovery collapses duplicate service names for one brand endpoint")
    func deduplicatesByBrandEndpointAndKeepsTheFriendlierName() throws {
        let address = try PrivateIPv4Address("192.168.10.30")
        let modelAdvertisement = DiscoveredTV(
            brand: .sony,
            reportedIdentifier: "sony-model-advertisement",
            displayName: "XBR-55X700D",
            modelName: "Google TV",
            address: address,
            controlPort: 6466
        )
        let roomAdvertisement = DiscoveredTV(
            brand: .sony,
            reportedIdentifier: "sony-room-advertisement",
            displayName: "Side Door TV",
            modelName: "Google TV",
            address: address,
            controlPort: 6466
        )
        let backend = DiscoveryBackendSpy(
            events: [.found(modelAdvertisement), .found(roomAdvertisement), .finished]
        )
        let store = TVDiscoveryStore(backend: backend, searchDuration: .milliseconds(50))

        store.start()

        #expect(store.televisions.count == 1)
        #expect(store.televisions[0].reportedIdentifier == modelAdvertisement.reportedIdentifier)
        #expect(store.televisions[0].displayName == roomAdvertisement.displayName)
        #expect(
            store.televisions[0].connectionTarget
                == TVConnectionTarget(
                    brand: modelAdvertisement.brand,
                    reportedDeviceID: modelAdvertisement.reportedIdentifier,
                    address: modelAdvertisement.address,
                    controlPort: modelAdvertisement.controlPort,
                    suggestedDisplayName: roomAdvertisement.displayName,
                    discoveryIdentifier: modelAdvertisement.reportedIdentifier
                )
        )
    }

    @MainActor
    @Test("Discovery does not replace a room name with a generic TV label")
    func keepsRoomNameOverGenericLabel() throws {
        let address = try PrivateIPv4Address("192.168.10.30")
        let roomAdvertisement = DiscoveredTV(
            brand: .sony,
            reportedIdentifier: "sony-room-advertisement",
            displayName: "Living Room",
            modelName: "Google TV",
            address: address,
            controlPort: 6466
        )
        let genericAdvertisement = DiscoveredTV(
            brand: .sony,
            reportedIdentifier: "sony-generic-advertisement",
            displayName: "TV",
            modelName: "Google TV",
            address: address,
            controlPort: 6466
        )
        let backend = DiscoveryBackendSpy(
            events: [.found(roomAdvertisement), .found(genericAdvertisement), .finished]
        )
        let store = TVDiscoveryStore(backend: backend, searchDuration: .milliseconds(50))

        store.start()

        #expect(store.televisions == [roomAdvertisement])
    }

    @MainActor
    @Test("Discovery keeps different brands at the same endpoint separate")
    func keepsSameEndpointAcrossBrandsSeparate() throws {
        let address = try PrivateIPv4Address("192.168.10.30")
        let sony = DiscoveredTV(
            brand: .sony,
            reportedIdentifier: "sony-shared-endpoint",
            displayName: "Living Room Sony",
            modelName: "Google TV",
            address: address,
            controlPort: 6466
        )
        let vizio = DiscoveredTV(
            brand: .vizio,
            reportedIdentifier: "vizio-shared-endpoint",
            displayName: "Living Room Vizio",
            modelName: "SmartCast",
            address: address,
            controlPort: 6466
        )
        let backend = DiscoveryBackendSpy(events: [.found(sony), .found(vizio), .finished])
        let store = TVDiscoveryStore(backend: backend, searchDuration: .milliseconds(50))

        store.start()

        #expect(store.televisions == [sony, vizio])
    }

    @MainActor
    @Test("Discovery keeps same-brand services on different control ports separate")
    func keepsDifferentControlEndpointsSeparate() throws {
        let address = try PrivateIPv4Address("192.168.10.30")
        let first = DiscoveredTV(
            brand: .sony,
            reportedIdentifier: "sony-remote-service",
            displayName: "Side Door TV",
            modelName: "Google TV",
            address: address,
            controlPort: 6466
        )
        let second = DiscoveredTV(
            brand: .sony,
            reportedIdentifier: "sony-other-service",
            displayName: "Side Door TV",
            modelName: "Google TV",
            address: address,
            controlPort: 6467
        )
        let backend = DiscoveryBackendSpy(events: [.found(first), .found(second), .finished])
        let store = TVDiscoveryStore(backend: backend, searchDuration: .milliseconds(50))

        store.start()

        #expect(store.televisions == [first, second])
    }

    @MainActor
    @Test("Discovery removes an old identity endpoint when it moves onto an existing endpoint")
    func deduplicatesIdentityMovingOntoExistingEndpoint() throws {
        let firstAddress = try PrivateIPv4Address("192.168.10.30")
        let secondAddress = try PrivateIPv4Address("192.168.10.31")
        let original = DiscoveredTV(
            brand: .sony,
            reportedIdentifier: "sony-moving-service",
            displayName: "Bedroom TV",
            modelName: "Google TV",
            address: firstAddress,
            controlPort: 6466
        )
        let existingEndpoint = DiscoveredTV(
            brand: .sony,
            reportedIdentifier: "sony-existing-service",
            displayName: "TV",
            modelName: "Google TV",
            address: secondAddress,
            controlPort: 6466
        )
        let moved = DiscoveredTV(
            brand: .sony,
            reportedIdentifier: original.reportedIdentifier,
            displayName: "Living Room TV",
            modelName: "Google TV",
            address: secondAddress,
            controlPort: 6466
        )
        let backend = DiscoveryBackendSpy(
            events: [.found(original), .found(existingEndpoint), .found(moved), .finished]
        )
        let store = TVDiscoveryStore(backend: backend, searchDuration: .milliseconds(50))

        store.start()

        #expect(store.televisions.count == 1)
        #expect(store.televisions[0].reportedIdentifier == existingEndpoint.reportedIdentifier)
        #expect(store.televisions[0].displayName == moved.displayName)
        #expect(
            store.televisions[0].connectionTarget
                == TVConnectionTarget(
                    brand: existingEndpoint.brand,
                    reportedDeviceID: existingEndpoint.reportedIdentifier,
                    address: existingEndpoint.address,
                    controlPort: existingEndpoint.controlPort,
                    suggestedDisplayName: moved.displayName,
                    discoveryIdentifier: existingEndpoint.reportedIdentifier
                )
        )
    }

    @MainActor
    @Test("A completed search with no verified TVs has a useful empty state")
    func representsNoResults() {
        let backend = DiscoveryBackendSpy(events: [.finished])
        let store = TVDiscoveryStore(backend: backend, searchDuration: .milliseconds(50))

        store.start()

        #expect(store.state == .noResults)
        #expect(store.televisions.isEmpty)
    }

    @MainActor
    @Test("A saved TV is resolved by stable identity after its IP address changes")
    func resolvesSavedIdentityAtNewAddress() async throws {
        let moved = DiscoveredTV(
            brand: .sony,
            reportedIdentifier: "saved-sony",
            displayName: "Bedroom TV",
            modelName: "Sony BRAVIA",
            address: try PrivateIPv4Address("192.168.10.91"),
            controlPort: 6466
        )
        let backend = DiscoveryBackendSpy(events: [.found(moved), .finished])
        let store = TVDiscoveryStore(backend: backend, searchDuration: .milliseconds(50))

        let target = await store.findDevice(stableDeviceKey: "sony:saved-sony")

        #expect(target == moved.connectionTarget)
        #expect(backend.startCount == 1)
    }

    @MainActor
    @Test("An early synchronous result does not end a different saved TV's lookup")
    func partialResultsStillWaitForSavedIdentity() async throws {
        let address = try PrivateIPv4Address(documentationAddressForTesting: "203.0.113.30")
        let early = DiscoveredTV(
            brand: .sony, reportedIdentifier: "synthetic-early-sony", displayName: "Synthetic Sony",
            modelName: "Synthetic TV", address: address, controlPort: 6466)
        let later = DiscoveredTV(
            brand: .vizio, reportedIdentifier: "synthetic-late-vizio", displayName: "Synthetic Vizio",
            modelName: "Synthetic TV", address: address, controlPort: 7345)
        let backend = ControllableDiscoveryBackend(initialEvents: [.found(early)])
        let store = TVDiscoveryStore(backend: backend)
        let lookup = Task { await store.findDevice(stableDeviceKey: later.id) }
        await backend.waitUntilStarted()
        #expect(store.state == .results)
        #expect(store.isSearching)
        backend.emit(.found(later))
        #expect(await lookup.value == later.connectionTarget)
        store.stop()
    }

    @MainActor
    @Test("Each saved-TV lookup refreshes a previously discovered endpoint")
    func refreshesSavedIdentityLookup() async throws {
        let secondAddress = try PrivateIPv4Address("192.168.10.92")
        let first = DiscoveredTV(
            reportedIdentifier: "moving-tv",
            displayName: "Living Room TV",
            modelName: "Samsung TV",
            address: try PrivateIPv4Address("192.168.10.91")
        )
        let second = DiscoveredTV(
            reportedIdentifier: "moving-tv",
            displayName: "Living Room TV",
            modelName: "Samsung TV",
            address: secondAddress
        )
        let backend = SequencedDiscoveryBackend(
            eventSequences: [
                [.found(first), .finished],
                [.found(second), .finished],
            ]
        )
        let store = TVDiscoveryStore(backend: backend, searchDuration: .milliseconds(50))

        _ = await store.findDevice(stableDeviceKey: first.id)
        let refreshed = await store.findDevice(stableDeviceKey: second.id)

        #expect(refreshed?.address == secondAddress)
        #expect(backend.startCount == 2)
    }

    @MainActor
    @Test("Saved-TV resolution ignores a different TV on the same network")
    func doesNotResolveDifferentIdentity() async throws {
        let other = DiscoveredTV(
            reportedIdentifier: "different-tv",
            displayName: "Other TV",
            modelName: "Samsung TV",
            address: try PrivateIPv4Address("192.168.10.92")
        )
        let backend = DiscoveryBackendSpy(events: [.found(other), .finished])
        let store = TVDiscoveryStore(backend: backend, searchDuration: .milliseconds(50))

        let target = await store.findDevice(stableDeviceKey: "samsung:saved-tv")

        #expect(target == nil)
    }

    @MainActor
    @Test("Cancelling a pending saved-TV lookup resumes it once without a stale result")
    func cancelsPendingIdentityLookup() async throws {
        let backend = ControllableDiscoveryBackend()
        let store = TVDiscoveryStore(backend: backend, searchDuration: .seconds(30))
        let lookup = Task {
            await store.findDevice(stableDeviceKey: "samsung:saved-tv")
        }
        await backend.waitUntilStarted()

        lookup.cancel()
        let result = await lookup.value
        backend.emit(
            .found(
                DiscoveredTV(
                    reportedIdentifier: "saved-tv",
                    displayName: "Living Room TV",
                    modelName: "Samsung TV",
                    address: try PrivateIPv4Address("192.168.10.93")
                )
            )
        )
        backend.emit(.finished)

        #expect(result == nil)
        #expect(backend.stopCount >= 1)
    }

    @MainActor
    @Test("An identity discarded by endpoint deduplication cannot resolve saved-TV recovery")
    func onlyCanonicalIdentityResolvesRecovery() async throws {
        let address = try PrivateIPv4Address("192.168.10.94")
        let canonical = DiscoveredTV(
            brand: .sony,
            reportedIdentifier: "canonical-tv",
            displayName: "Living Room TV",
            modelName: "Sony TV",
            address: address,
            controlPort: 6466
        )
        let conflicting = DiscoveredTV(
            brand: .sony,
            reportedIdentifier: "discarded-tv",
            displayName: "TV",
            modelName: "Sony TV",
            address: address,
            controlPort: 6466
        )
        let backend = ControllableDiscoveryBackend()
        let store = TVDiscoveryStore(backend: backend, searchDuration: .seconds(30))
        let lookup = Task {
            await store.findDevice(stableDeviceKey: conflicting.id)
        }
        await backend.waitUntilStarted()

        backend.emit(.found(canonical))
        backend.emit(.found(conflicting))
        backend.emit(.finished)

        #expect(await lookup.value == nil)
        #expect(store.televisions == [canonical])
    }

    @MainActor
    @Test("Local-network policy denial remains distinct from a generic discovery failure")
    func representsPermissionDenial() async {
        let backend = DiscoveryBackendSpy(events: [.permissionDenied])
        let store = TVDiscoveryStore(backend: backend, searchDuration: .milliseconds(10))

        store.start()
        try? await Task.sleep(for: .milliseconds(20))

        #expect(store.state == .permissionDenied)
        #expect(store.televisions.isEmpty)
    }

    @MainActor
    @Test("A failed search can recover to verified results")
    func recoversFromFailure() throws {
        let television = DiscoveredTV(
            reportedIdentifier: "recovered-tv",
            displayName: "Living Room TV",
            modelName: "Samsung Q70A",
            address: try PrivateIPv4Address("192.168.10.20")
        )
        let backend = SequencedDiscoveryBackend(
            eventSequences: [
                [.failed],
                [.found(television), .finished],
            ]
        )
        let store = TVDiscoveryStore(backend: backend, searchDuration: .milliseconds(50))

        store.start()
        #expect(store.state == .failed)

        store.start()
        #expect(store.state == .results)
        #expect(store.televisions == [television])
        #expect(backend.startCount == 2)
    }

    @MainActor
    @Test("Stopping discovery cancels its backend and timeout")
    func stopCancelsSearch() async {
        let backend = DiscoveryBackendSpy(events: [])
        let store = TVDiscoveryStore(backend: backend, searchDuration: .milliseconds(10))

        store.start()
        store.stop()
        try? await Task.sleep(for: .milliseconds(20))

        #expect(backend.stopCount >= 2)
        #expect(store.state == .idle)
        #expect(store.televisions.isEmpty)
    }

    @Test("A discovered TV never describes its network address")
    func redactsAddressInDescriptions() throws {
        let television = DiscoveredTV(
            reportedIdentifier: "same-tv",
            displayName: "Living Room TV",
            modelName: "Samsung Q70A",
            address: try PrivateIPv4Address("192.168.10.20")
        )

        #expect(television.description == "DiscoveredTV(redacted)")
        #expect(!television.description.contains(television.address.rawValue))
        #expect(!television.debugDescription.contains(television.address.rawValue))
    }
}

@MainActor
private final class DiscoveryBackendSpy: TVDiscoveryBackend {
    private let events: [TVDiscoveryBackendEvent]
    private(set) var startCount = 0
    private(set) var stopCount = 0

    init(events: [TVDiscoveryBackendEvent]) {
        self.events = events
    }

    deinit {}

    func start(
        eventHandler: @escaping @MainActor @Sendable (TVDiscoveryBackendEvent) -> Void
    ) {
        startCount += 1
        events.forEach(eventHandler)
    }

    func stop() {
        stopCount += 1
    }
}

@MainActor
private final class SequencedDiscoveryBackend: TVDiscoveryBackend {
    private var eventSequences: [[TVDiscoveryBackendEvent]]
    private(set) var startCount = 0

    init(eventSequences: [[TVDiscoveryBackendEvent]]) {
        self.eventSequences = eventSequences
    }

    deinit {}

    func start(
        eventHandler: @escaping @MainActor @Sendable (TVDiscoveryBackendEvent) -> Void
    ) {
        startCount += 1
        guard !eventSequences.isEmpty else { return }
        eventSequences.removeFirst().forEach(eventHandler)
    }

    func stop() {}
}

@MainActor
private final class ControllableDiscoveryBackend: TVDiscoveryBackend {
    private let initialEvents: [TVDiscoveryBackendEvent]
    init(initialEvents: [TVDiscoveryBackendEvent] = []) { self.initialEvents = initialEvents }
    private var eventHandler: (@MainActor @Sendable (TVDiscoveryBackendEvent) -> Void)?
    private(set) var startCount = 0
    private(set) var stopCount = 0

    func start(
        eventHandler: @escaping @MainActor @Sendable (TVDiscoveryBackendEvent) -> Void
    ) {
        startCount += 1
        self.eventHandler = eventHandler
        initialEvents.forEach(eventHandler)
    }

    func stop() {
        stopCount += 1
    }

    func emit(_ event: TVDiscoveryBackendEvent) {
        eventHandler?(event)
    }

    func waitUntilStarted() async {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while startCount == 0, ContinuousClock.now < deadline {
            await Task.yield()
        }
        #expect(startCount == 1)
    }
}
