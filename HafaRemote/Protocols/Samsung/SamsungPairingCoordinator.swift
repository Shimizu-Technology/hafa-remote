import Foundation

protocol SamsungPairingCoordinating: TVDriver {
    func pair(
        addressText: String,
        onWaitingForApproval: @escaping @Sendable @MainActor () async -> Void
    ) async throws -> ConnectedTV
    func pair(
        target: TVConnectionTarget,
        onWaitingForApproval: @escaping @Sendable @MainActor () async -> Void
    ) async throws -> ConnectedTV
    func send(_ command: RemoteCommand) async throws
    func sendText(_ input: RemoteTextInput) async throws
    func checkConnection() async throws
    func forget(addressText: String) async throws
    func forget(addressText: String, reportedDeviceID: String?) async throws
    /// Deletes saved Samsung authentication material without requiring transport teardown.
    func removeCredential(addressText: String, reportedDeviceID: String?) async throws
    func disconnect() async
}

extension SamsungPairingCoordinating {
    func pair(
        target: TVConnectionTarget,
        onWaitingForApproval: @escaping @Sendable @MainActor () async -> Void
    ) async throws -> ConnectedTV {
        let television = try await pair(
            addressText: target.address.rawValue,
            onWaitingForApproval: onWaitingForApproval
        )
        do {
            try target.validateConnectedIdentity(television)
        } catch {
            await disconnect()
            throw error
        }
        return television
    }

    func checkConnection() async throws {}

    func sendSelect() async throws {
        try await send(.select)
    }

    func sendText(_ input: RemoteTextInput) async throws {
        throw TVDriverError.unsupportedTextInput
    }

    func forget(addressText: String, reportedDeviceID: String?) async throws {
        try await forget(addressText: addressText)
    }

    /// Refuses to treat a potentially destructive legacy forget as credential-only.
    func removeCredential(addressText: String, reportedDeviceID: String?) async throws {
        throw RemoteCredentialRemovalError.unsupported
    }
}

/// Coordinates capability validation, secure connection, and credential persistence.
actor SamsungPairingCoordinator: SamsungPairingCoordinating {
    private let deviceInfoProvider: any SamsungDeviceInfoProviding
    private let credentialStore: any SamsungPairingCredentialStoring
    private let transport: any SamsungTransporting
    private var activeTV: ConnectedTV?
    private var activeAttemptID: SamsungConnectionAttemptID?
    private var mostRecentIdentityByAddress: [PrivateIPv4Address: SamsungPairingCredentialIdentity] = [:]
    /// Removal counters let an attempt that outlives its cancellation detect that
    /// the user removed this TV's stable pairing, so it never saves or restores it
    /// again. Address-only removal targets only the legacy credential, as before.
    private var credentialRemovalCount = 0
    private var lastRemovalByIdentity: [SamsungPairingCredentialIdentity: Int] = [:]

    init(
        deviceInfoProvider: any SamsungDeviceInfoProviding,
        credentialStore: any SamsungPairingCredentialStoring,
        transport: any SamsungTransporting
    ) {
        self.deviceInfoProvider = deviceInfoProvider
        self.credentialStore = credentialStore
        self.transport = transport
    }

    func pair(
        addressText: String,
        onWaitingForApproval: @escaping @Sendable @MainActor () async -> Void = {}
    ) async throws -> ConnectedTV {
        try await pair(
            address: try PrivateIPv4Address(addressText.trimmingCharacters(in: .whitespacesAndNewlines)),
            target: nil,
            onWaitingForApproval: onWaitingForApproval
        )
    }

    func pair(
        target: TVConnectionTarget,
        onWaitingForApproval: @escaping @Sendable @MainActor () async -> Void
    ) async throws -> ConnectedTV {
        guard target.brand == .samsung else { throw TVDriverError.savedDeviceIdentityMismatch }
        return try await pair(
            address: target.address,
            target: target,
            onWaitingForApproval: onWaitingForApproval
        )
    }

    private func pair(
        address: PrivateIPv4Address,
        target: TVConnectionTarget?,
        onWaitingForApproval: @escaping @Sendable @MainActor () async -> Void
    ) async throws -> ConnectedTV {
        guard activeAttemptID == nil else {
            throw SamsungPairingCoordinatorError.pairingInProgress
        }
        activeTV = nil
        let attemptID = SamsungConnectionAttemptID()
        activeAttemptID = attemptID
        defer {
            if activeAttemptID == attemptID {
                activeAttemptID = nil
            }
        }

        let transport = transport
        let removalCountAtStart = credentialRemovalCount
        var attemptedAddress: PrivateIPv4Address?
        var attemptedIdentity: SamsungPairingCredentialIdentity?
        var previousCredential: SamsungPairingCredential?
        var credentialSaveStarted = false
        return try await withTaskCancellationHandler {
            do {
                try Task.checkCancellation()
                attemptedAddress = address
                let deviceInfo = try await deviceInfoProvider.fetchDeviceInfo(at: address)
                try Task.checkCancellation()
                try target?.validateReportedIdentity(deviceInfo.reportedDeviceID)
                guard deviceInfo.supportsTokenAuthentication else {
                    throw SamsungPairingCoordinatorError.unsupportedTokenAuthentication
                }
                let identity = try SamsungPairingCredentialIdentity(
                    reportedDeviceID: deviceInfo.reportedDeviceID
                )
                attemptedIdentity = identity
                mostRecentIdentityByAddress[address] = identity

                let existingCredential = try await credentialStore.credential(
                    for: identity,
                    discardingLegacyCredentialFor: address
                )
                previousCredential = existingCredential
                try Task.checkCancellation()
                if existingCredential == nil {
                    await onWaitingForApproval()
                    try Task.checkCancellation()
                }
                let credential: SamsungPairingCredential
                do {
                    credential = try await transport.connect(
                        to: address,
                        using: existingCredential,
                        attemptID: attemptID
                    )
                } catch SamsungConnectionError.denied where existingCredential != nil {
                    throw SamsungPairingRepairError(
                        reason: .savedPairingRejected, address: address, identity: identity)
                } catch SamsungConnectionError.certificateChanged {
                    guard existingCredential != nil else {
                        throw SamsungPairingCoordinatorError.certificateChanged
                    }
                    throw SamsungPairingRepairError(
                        reason: .certificateChanged, address: address, identity: identity)
                }
                try Task.checkCancellation()
                guard
                    !credentialWasRemoved(since: removalCountAtStart, identity: identity)
                else { throw CancellationError() }
                credentialSaveStarted = true
                try await credentialStore.save(credential, for: identity)
                try Task.checkCancellation()
                if credentialWasRemoved(since: removalCountAtStart, identity: identity) {
                    // The pairing was removed while this save was in flight.
                    throw CancellationError()
                }

                let baseTelevision = ConnectedTV(
                    brand: .samsung,
                    reportedDeviceID: deviceInfo.reportedDeviceID,
                    address: address,
                    modelName: deviceInfo.modelName,
                    firmwareVersion: deviceInfo.firmwareVersion,
                    networkConnection: deviceInfo.networkConnection,
                    macAddress: deviceInfo.macAddress,
                    powerState: deviceInfo.powerState
                )
                let television = baseTelevision.applying(
                    TVSessionObservation(
                        stableDeviceKey: baseTelevision.stableDeviceKey,
                        powerState: baseTelevision.powerState,
                        protocolReportedCapabilities: baseTelevision.capabilities.subtracting([.favoriteApps])
                    ))
                activeTV = television
                return television
            } catch {
                guard Task.isCancelled || error is CancellationError else {
                    await transport.disconnect(attemptID: attemptID)
                    throw error
                }
                // The cancellation handler is best-effort and may run before a
                // suspension resumes. This ordered cleanup closes anything that
                // was created in that interval before pair exits.
                await transport.disconnect(attemptID: attemptID)
                if credentialSaveStarted, let attemptedAddress, let attemptedIdentity {
                    if credentialWasRemoved(since: removalCountAtStart, identity: attemptedIdentity) {
                        try? await credentialStore.removeCredential(
                            for: attemptedIdentity,
                            legacyAddress: attemptedAddress
                        )
                    } else if let previousCredential {
                        try? await credentialStore.save(previousCredential, for: attemptedIdentity)
                        // A removal can run while the restore awaits the store.
                        if credentialWasRemoved(since: removalCountAtStart, identity: attemptedIdentity) {
                            try? await credentialStore.removeCredential(
                                for: attemptedIdentity,
                                legacyAddress: attemptedAddress
                            )
                        }
                    } else {
                        try? await credentialStore.removeCredential(
                            for: attemptedIdentity,
                            legacyAddress: attemptedAddress
                        )
                    }
                }
                throw CancellationError()
            }
        } onCancel: {
            Task {
                await transport.disconnect(attemptID: attemptID)
            }
        }
    }

    func convenience(_ request: TVConvenienceRequest) async throws -> TVConvenienceResponse {
        try await convenience(request) { _, write in try await write() }
    }

    func convenience(_ request: TVConvenienceRequest, scheduleWrite: @escaping TVConvenienceWriteScheduler)
        async throws -> TVConvenienceResponse
    {
        let expectedKey = activeTV?.stableDeviceKey
        let response = try await transport.convenience(request, scheduleWrite: scheduleWrite)
        try Task.checkCancellation()
        guard activeTV?.stableDeviceKey == expectedKey else { throw CancellationError() }
        if case .apps = response, let tv = activeTV {
            activeTV = tv.applying(
                TVSessionObservation(
                    stableDeviceKey: tv.stableDeviceKey, powerState: tv.powerState,
                    protocolReportedCapabilities: tv.capabilities.union([.favoriteApps])))
        }
        return response
    }

    func send(_ command: RemoteCommand) async throws {
        try await transport.send(command)
    }

    func sendText(_ input: RemoteTextInput) async throws {
        try await transport.sendText(input)
    }

    func checkConnection() async throws {
        try await transport.checkConnection()
    }

    func peerLiveness() async -> TVPeerLiveness? {
        await transport.peerLiveness()
    }

    func forget(addressText: String) async throws {
        try await forget(addressText: addressText, reportedDeviceID: nil)
    }

    func forget(addressText: String, reportedDeviceID: String?) async throws {
        try Task.checkCancellation()
        await transport.disconnect()
        try await removeCredential(addressText: addressText, reportedDeviceID: reportedDeviceID)
    }

    /// Deletes Samsung authentication material while leaving an unrelated transport intact.
    func removeCredential(addressText: String, reportedDeviceID: String?) async throws {
        try Task.checkCancellation()
        let trimmedAddress = addressText.trimmingCharacters(in: .whitespacesAndNewlines)
        let persistedIdentity = try reportedDeviceID.map {
            try SamsungPairingCredentialIdentity(reportedDeviceID: $0)
        }
        if let persistedIdentity { recordCredentialRemoval(identity: persistedIdentity) }
        if let identity = persistedIdentity {
            let legacyAddress = try? PrivateIPv4Address(trimmedAddress)
            try await credentialStore.removeCredential(for: identity, legacyAddress: legacyAddress)
            if let legacyAddress {
                mostRecentIdentityByAddress[legacyAddress] = nil
            }
        } else {
            let address = try PrivateIPv4Address(trimmedAddress)
            // No stable identity is available, so the store may only discard the
            // unsafe address-keyed alpha credential. A discovery request is never
            // required to forget locally held authentication material.
            try await credentialStore.removeLegacyCredential(for: address)
            mostRecentIdentityByAddress[address] = nil
        }
    }

    /// Recorded before the store is touched, so a save that completes later still sees it.
    private func recordCredentialRemoval(identity: SamsungPairingCredentialIdentity) {
        credentialRemovalCount += 1
        lastRemovalByIdentity[identity] = credentialRemovalCount
    }

    private func credentialWasRemoved(since count: Int, identity: SamsungPairingCredentialIdentity) -> Bool {
        (lastRemovalByIdentity[identity] ?? 0) > count
    }

    func sessionObservation() async throws -> TVSessionObservation? {
        guard let activeTV else { return nil }
        let info = try await deviceInfoProvider.fetchDeviceInfo(at: activeTV.address)
        try Task.checkCancellation()
        guard info.reportedDeviceID == activeTV.reportedDeviceID else {
            throw TVDriverError.savedDeviceIdentityMismatch
        }
        guard let currentTV = self.activeTV, currentTV.stableDeviceKey == activeTV.stableDeviceKey else {
            throw CancellationError()
        }
        return TVSessionObservation(
            stableDeviceKey: currentTV.stableDeviceKey, powerState: info.powerState,
            protocolReportedCapabilities: currentTV.capabilities)
    }

    func disconnect() async {
        activeTV = nil
        await transport.disconnect()
    }
}

/// Carries the credential identity selected after this attempt's fresh preflight.
struct SamsungPairingRepairError: LocalizedError, Equatable, Sendable {
    let reason: SamsungPairingCoordinatorError
    let address: PrivateIPv4Address
    let identity: SamsungPairingCredentialIdentity

    var errorDescription: String? { reason.errorDescription }
}

enum SamsungPairingCoordinatorError: LocalizedError, Equatable, Sendable {
    case pairingInProgress
    case unsupportedTokenAuthentication
    case certificateChanged
    case savedPairingRejected

    var canForgetPairing: Bool {
        self == .certificateChanged || self == .savedPairingRejected
    }

    var errorDescription: String? {
        switch self {
        case .pairingInProgress:
            "A TV connection is already in progress."
        case .unsupportedTokenAuthentication:
            "This TV does not report the secure token pairing required by Hafa Remote."
        case .certificateChanged:
            "This TV's security identity changed. Remove its saved pairing before reconnecting."
        case .savedPairingRejected:
            "The TV no longer accepts its saved pairing. Remove it and approve Hafa Remote again."
        }
    }
}
