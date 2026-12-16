@preconcurrency import Foundation
import Observation

/// A nearby TV candidate validated by its brand-specific discovery backend.
struct DiscoveredTV: Identifiable, Equatable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    let brand: TVBrand
    let reportedIdentifier: String
    let discoveryIdentifier: String?
    /// Stable ID obtained from the Samsung device-information endpoint.
    let verifiedDeviceID: String?
    let displayName: String
    let modelName: String
    let address: PrivateIPv4Address
    let controlPort: UInt16?

    init(
        brand: TVBrand = .samsung,
        reportedIdentifier: String,
        displayName: String,
        modelName: String,
        address: PrivateIPv4Address,
        controlPort: UInt16? = nil,
        verifiedDeviceID: String? = nil,
        includesDiscoveryAlias: Bool = true
    ) {
        self.brand = brand
        self.reportedIdentifier = reportedIdentifier
        self.discoveryIdentifier = includesDiscoveryAlias ? reportedIdentifier : nil
        self.verifiedDeviceID = verifiedDeviceID
        self.displayName = displayName
        self.modelName = modelName
        self.address = address
        self.controlPort = controlPort
    }

    var id: String { "\(brand.rawValue):\(verifiedDeviceID ?? reportedIdentifier)" }

    var connectionTarget: TVConnectionTarget {
        TVConnectionTarget(
            brand: brand,
            reportedDeviceID: verifiedDeviceID ?? reportedIdentifier,
            address: address,
            controlPort: controlPort,
            suggestedDisplayName: displayName,
            discoveryIdentifier: discoveryIdentifier,
            expectedDiscoveredDeviceID: verifiedDeviceID
        )
    }

    fileprivate func matchesDiscoveryKey(_ key: String, expectedSavedDeviceID: String?) -> Bool {
        if let verifiedDeviceID, let expectedSavedDeviceID {
            return key.hasPrefix("\(brand.rawValue):") && verifiedDeviceID == expectedSavedDeviceID
        }
        return id == key
    }

    var description: String { "DiscoveredTV(redacted)" }
    var debugDescription: String { description }
}

enum TVDiscoveryState: Equatable, Sendable {
    case idle
    case searching
    case results
    case noResults
    case permissionDenied
    case failed
}

enum TVDiscoveryBackendEvent: Sendable {
    case found(DiscoveredTV)
    case progress(TVDiscoveryProgress)
    case finished
    case permissionDenied
    case failed
}

/// Reviewed categories only: never carries service names, TXT data or network identifiers.
enum TVDiscoveryStage: String, CaseIterable, Sendable {
    case browsing = "Search started"
    case advertised = "TV advertisement found"
    case resolved = "TV service resolved"
    case resolutionFailed = "TV service could not be resolved"
    case resolutionRetrying = "Retrying TV service resolution"
    case endpointRejected = "TV endpoint was not supported"
    case browserFailed = "Brand search failed"
    case permissionDenied = "Local Network access denied"
    case candidateReady = "Pairing candidate found"
    case noAdvertisement = "No TV advertisement found"
}

struct TVDiscoveryProgress: Hashable, Sendable {
    let brand: TVBrand
    let stage: TVDiscoveryStage
}

@MainActor
protocol TVDiscoveryBackend: AnyObject {
    func start(
        eventHandler: @escaping @MainActor @Sendable (TVDiscoveryBackendEvent) -> Void
    )
    func stop()
}

/// Owns the user-visible discovery lifecycle and brand-scoped result set.
@MainActor
@Observable
final class TVDiscoveryStore {
    private struct IdentityWaiter {
        let stableDeviceKey: String
        let expectedSavedDeviceID: String?
        let continuation: CheckedContinuation<TVConnectionTarget?, Never>
    }

    private static let genericDisplayNames: Set<String> = [
        "android tv", "google tv", "samsung tv", "smart tv", "smartcast", "sony tv", "television",
        "tv", "vizio tv",
    ]

    private(set) var state: TVDiscoveryState = .idle
    private(set) var televisions: [DiscoveredTV] = []
    private(set) var progress: [TVDiscoveryProgress] = []
    private(set) var isSearching = false

    @ObservationIgnored private let backend: any TVDiscoveryBackend
    @ObservationIgnored private let searchDuration: Duration
    @ObservationIgnored private let clock: any RemoteSessionClock
    @ObservationIgnored private var timeoutTask: Task<Void, Never>?
    @ObservationIgnored private var scanGeneration = UUID()
    @ObservationIgnored private var identityWaiters: [UUID: IdentityWaiter] = [:]
    @ObservationIgnored private var progressHandler: (@MainActor (TVDiscoveryProgress) -> Void)?
    @ObservationIgnored private var verifiedSamsungCandidates: [String: DiscoveredTV] = [:]
    @ObservationIgnored private var samsungEndpointOwners: [PrivateIPv4Address: String] = [:]

    init(
        backend: (any TVDiscoveryBackend)? = nil,
        searchDuration: Duration = .seconds(12),
        clock: any RemoteSessionClock = ContinuousRemoteSessionClock()
    ) {
        self.backend = backend ?? Self.defaultBackend()
        self.searchDuration = searchDuration
        self.clock = clock
    }

    private static func defaultBackend() -> any TVDiscoveryBackend {
        guard TVBuildFlavor.isConfigured else { return DisabledTVDiscoveryBackend() }
        #if HAFA_PUBLIC_BUILD
            return SamsungBonjourDiscoveryBackend()
        #else
            return CompositeTVDiscoveryBackend(backends: [
                SamsungBonjourDiscoveryBackend(), SonyBonjourDiscoveryBackend(),
                VizioBonjourDiscoveryBackend(),
            ])
        #endif
    }

    func start(onProgress: (@MainActor (TVDiscoveryProgress) -> Void)? = nil) {
        stop(resetState: false)
        televisions = []
        verifiedSamsungCandidates.removeAll()
        samsungEndpointOwners.removeAll()
        progress = []
        progressHandler = onProgress
        isSearching = true
        state = .searching
        let generation = scanGeneration

        timeoutTask = Task { [weak self, searchDuration, clock] in
            do {
                try await clock.sleep(for: searchDuration)
            } catch {
                return
            }
            guard !Task.isCancelled, let self, self.scanGeneration == generation else { return }
            self.finishSearch()
        }

        backend.start { [weak self] event in
            self?.receive(event, generation: generation)
        }
    }

    func stop() {
        stop(resetState: true)
        finishIdentityWaiters()
    }

    /// Finds a previously saved TV by stable brand-scoped identity, regardless of its current IP.
    func findDevice(stableDeviceKey: String, expectedSavedDeviceID: String? = nil) async
        -> TVConnectionTarget?
    {
        // A remembered endpoint is only a cache. Every recovery attempt needs a
        // new scan so a second DHCP move cannot reuse the previous result.
        start()
        let match = televisions.first {
            $0.matchesDiscoveryKey(stableDeviceKey, expectedSavedDeviceID: expectedSavedDeviceID)
        }
        guard isSearching else {
            return match?.connectionTarget
        }

        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: nil)
                } else if let match {
                    continuation.resume(returning: match.connectionTarget)
                } else {
                    identityWaiters[waiterID] = IdentityWaiter(
                        stableDeviceKey: stableDeviceKey,
                        expectedSavedDeviceID: expectedSavedDeviceID,
                        continuation: continuation
                    )
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancelIdentityWaiter(waiterID)
            }
        }
    }

    private func stop(resetState: Bool) {
        // Invalidate producers before cancellation can synchronously call back.
        scanGeneration = UUID()
        isSearching = false
        progressHandler = nil
        timeoutTask?.cancel()
        timeoutTask = nil
        backend.stop()
        if resetState, state == .searching {
            state = televisions.isEmpty ? .idle : .results
        }
    }

    private func receive(_ event: TVDiscoveryBackendEvent, generation: UUID) {
        guard scanGeneration == generation, state == .searching || state == .results else { return }

        switch event {
        case .progress(let update):
            recordProgress(update)
        case .found(let television):
            guard TVDistributionPolicy.current.permits(television.brand) else { return }
            recordProgress(TVDiscoveryProgress(brand: television.brand, stage: .candidateReady))
            guard scanGeneration == generation else { return }
            let canonical: DiscoveredTV?
            if television.brand == .samsung, let identity = television.verifiedDeviceID {
                canonical = mergeVerifiedSamsungCandidate(television, identity: identity)
            } else {
                canonical = mergeUnverifiedCandidate(television)
            }
            televisions.sort {
                let nameOrder = $0.displayName.localizedCaseInsensitiveCompare($1.displayName)
                if nameOrder != .orderedSame {
                    return nameOrder == .orderedAscending
                }
                if $0.brand != $1.brand { return $0.brand.rawValue < $1.brand.rawValue }
                // Same-named TVs keep a stable order between discovery events.
                if $0.address != $1.address { return $0.address.rawValue < $1.address.rawValue }
                if $0.controlPort != $1.controlPort { return ($0.controlPort ?? 0) < ($1.controlPort ?? 0) }
                return $0.id < $1.id
            }
            state = .results
            if let canonical {
                resolveIdentityWaiters(with: canonical)
            }
        case .finished:
            finishSearch()
        case .permissionDenied:
            stop(resetState: false)
            state = televisions.isEmpty ? .permissionDenied : .results
            finishIdentityWaiters()
        case .failed:
            stop(resetState: false)
            state = televisions.isEmpty ? .failed : .results
            finishIdentityWaiters()
        }
    }

    private func mergeVerifiedSamsungCandidate(_ television: DiscoveredTV, identity: String) -> DiscoveredTV {
        // Keep identity and endpoint evidence separately. A superseded endpoint
        // stays hidden until a new REST response confirms who is there.
        // A later record at the same endpoint without a corroborated alias (a stale cached
        // advertisement) must not erase the alias and name this TV's own record proved.
        var television = television
        if let existing = verifiedSamsungCandidates[identity], existing.address == television.address,
            existing.discoveryIdentifier != nil, television.discoveryIdentifier == nil
        {
            television = existing
        }
        verifiedSamsungCandidates[identity] = television
        samsungEndpointOwners[television.address] = identity
        televisions.removeAll {
            $0.brand == .samsung
                && ($0.verifiedDeviceID != nil || $0.id == television.id || $0.address == television.address)
        }
        televisions.append(
            contentsOf: verifiedSamsungCandidates.values.filter {
                samsungEndpointOwners[$0.address] == $0.verifiedDeviceID
            })
        return television
    }

    private func mergeUnverifiedCandidate(_ television: DiscoveredTV) -> DiscoveredTV? {
        if television.brand == .samsung,
            samsungEndpointOwners[television.address] != nil
                || televisions.contains(where: { $0.id == television.id && $0.verifiedDeviceID != nil })
        {
            return nil
        }
        let existing = televisions.first {
            $0.brand == television.brand && $0.address == television.address
                && $0.controlPort == television.controlPort
        }
        guard let existing, existing.id != television.id else {
            televisions.removeAll { $0.id == television.id }
            televisions.append(television)
            return television
        }
        televisions.removeAll { $0.id == television.id }
        if Self.displayNameScore(television.displayName) > Self.displayNameScore(existing.displayName),
            let index = televisions.firstIndex(where: { $0.id == existing.id })
        {
            televisions[index] = DiscoveredTV(
                brand: existing.brand,
                reportedIdentifier: existing.reportedIdentifier,
                displayName: television.displayName,
                modelName: existing.modelName,
                address: existing.address,
                controlPort: existing.controlPort
            )
        }
        // An endpoint duplicate with a different service identity is only a
        // display-name update. Its service ID cannot resolve a saved lookup.
        return nil
    }

    private func finishSearch() {
        let generation = scanGeneration
        for brand in TVDistributionPolicy.current.permittedBrands {
            let observed = stages(for: brand)
            if observed.isEmpty || observed == [.browsing] {
                recordProgress(TVDiscoveryProgress(brand: brand, stage: .noAdvertisement))
                guard scanGeneration == generation else { return }
            }
        }
        let hasPermissionFailure = progress.contains { $0.stage == .permissionDenied }
        let hasBrowserFailure = progress.contains { $0.stage == .browserFailed }
        stop(resetState: false)
        if !televisions.isEmpty {
            state = .results
        } else if hasPermissionFailure {
            state = .permissionDenied
        } else if hasBrowserFailure {
            state = .failed
        } else {
            state = .noResults
        }
        finishIdentityWaiters()
    }

    private func recordProgress(_ update: TVDiscoveryProgress) {
        guard TVDistributionPolicy.current.permits(update.brand), !progress.contains(update) else { return }
        progress.append(update)
        progressHandler?(update)
    }

    func stages(for brand: TVBrand) -> Set<TVDiscoveryStage> {
        Set(progress.filter { $0.brand == brand }.map(\.stage))
    }

    var hasSearchIssues: Bool {
        progress.contains {
            [.resolutionFailed, .endpointRejected, .browserFailed, .permissionDenied].contains($0.stage)
        }
    }

    func searchDetail(for brand: TVBrand) -> String {
        let stages = stages(for: brand)
        if stages.contains(.candidateReady) {
            return "TV found. Selecting it checks its identity and pairing support."
        }
        if stages.contains(.permissionDenied) { return "Allow Local Network access in iPhone Settings." }
        if stages.contains(.browserFailed) { return "Search could not start. Try scanning again." }
        if isSearching, stages.contains(.resolutionRetrying) {
            return "Reading this TV's connection details again…"
        }
        if stages.contains(.resolutionFailed) {
            return
                "A TV announced itself, but its connection details could not be read. Scan again or try its TV address."
        }
        if stages.contains(.endpointRejected) {
            return
                "A TV was found, but its connection could not be accepted. Check compatibility or try its TV address."
        }
        if isSearching { return "Searching for TVs…" }
        if stages.contains(.advertised) {
            return "A TV announced itself, but setup did not finish. Scan again or try its TV address."
        }
        return "Not found during this search."
    }

    private func resolveIdentityWaiters(with television: DiscoveredTV) {
        let matches = identityWaiters.filter {
            television.matchesDiscoveryKey(
                $0.value.stableDeviceKey, expectedSavedDeviceID: $0.value.expectedSavedDeviceID
            )
        }
        for (id, waiter) in matches {
            identityWaiters[id] = nil
            waiter.continuation.resume(returning: television.connectionTarget)
        }
    }

    private func finishIdentityWaiters() {
        let waiters = identityWaiters.values
        identityWaiters.removeAll()
        for waiter in waiters {
            waiter.continuation.resume(returning: nil)
        }
    }

    private func cancelIdentityWaiter(_ id: UUID) {
        identityWaiters.removeValue(forKey: id)?.continuation.resume(returning: nil)
    }

    private static func displayNameScore(_ name: String) -> Int {
        let normalized = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowercased = normalized.lowercased()
        var score = 0
        if normalized.contains(" ") { score += 1 }
        if lowercased.contains("tv") { score += 2 }
        if normalized.contains(where: { $0.isNumber }) { score -= 1 }
        if genericDisplayNames.contains(lowercased) {
            score -= 3
        }
        return score
    }
}

/// Non-secret metadata included in Samsung's `_samsungmsf._tcp` Bonjour record.
struct SamsungBonjourMetadata: Equatable, Sendable {
    let reportedIdentifier: String
    let displayName: String
    let advertisedModelName: String?

    init?(txtRecordData: Data?, serviceName: String) {
        guard let txtRecordData else { return nil }
        let record = NetService.dictionary(fromTXTRecord: txtRecordData)

        guard let identifier = Self.value(for: "id", in: record) else { return nil }
        let normalizedIdentifier = identifier.lowercased()
        guard !normalizedIdentifier.isEmpty else { return nil }

        reportedIdentifier = normalizedIdentifier
        displayName = Self.cleaned(
            Self.value(for: "fn", in: record) ?? serviceName,
            fallback: TVBrand.samsung.defaultDeviceName
        )
        advertisedModelName = Self.value(for: "md", in: record).map {
            Self.cleaned($0, fallback: TVBrand.samsung.defaultDeviceName)
        }
    }

    func candidate(at address: PrivateIPv4Address, deviceInfo: SamsungDeviceInfo) -> DiscoveredTV {
        // A cached Bonjour record may now resolve to another television.
        // Keep its metadata only if the REST identity corroborates the alias.
        let aliasMatches = [deviceInfo.reportedDeviceID, deviceInfo.discoveryDUID]
            .compactMap { $0 }
            .contains { Self.normalizedIdentity($0) == Self.normalizedIdentity(reportedIdentifier) }
        let fallbackName = aliasMatches ? displayName : TVBrand.samsung.defaultDeviceName
        let name = deviceInfo.displayName.map { Self.cleaned($0, fallback: fallbackName) } ?? fallbackName
        return DiscoveredTV(
            reportedIdentifier: aliasMatches ? reportedIdentifier : deviceInfo.reportedDeviceID,
            displayName: name,
            modelName: deviceInfo.modelName,
            address: address,
            verifiedDeviceID: deviceInfo.reportedDeviceID,
            includesDiscoveryAlias: aliasMatches
        )
    }

    private static func normalizedIdentity(_ identity: String) -> String {
        let lowercased = identity.lowercased()
        return lowercased.hasPrefix("uuid:") ? String(lowercased.dropFirst(5)) : lowercased
    }

    private static func value(for key: String, in record: [String: Data]) -> String? {
        guard let data = record[key], let value = String(data: data, encoding: .utf8) else {
            return nil
        }
        let cleanedValue = cleaned(value, fallback: "")
        return cleanedValue.isEmpty ? nil : cleanedValue
    }

    private static func cleaned(_ value: String, fallback: String) -> String {
        let scalars = value.unicodeScalars.filter {
            !CharacterSet.controlCharacters.contains($0)
        }
        let trimmed = String(String.UnicodeScalarView(scalars))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? fallback : String(trimmed.prefix(80))
    }
}

/// Discovers Samsung TVs through their Bonjour advertisement, then verifies each
/// candidate through the same local device-information endpoint used for pairing.
@MainActor
final class SamsungBonjourDiscoveryBackend: NSObject, TVDiscoveryBackend {
    private struct ValidationOperation {
        let id: UUID
        let task: Task<Void, Never>
    }

    private static let serviceType = "_samsungmsf._tcp."
    private static let policyDeniedErrorCode = -72_008

    private let deviceInfoProvider: any SamsungDeviceInfoProviding
    private var browser: NetServiceBrowser?
    private var services: [ObjectIdentifier: NetService] = [:]
    private var validationTasks: [ObjectIdentifier: ValidationOperation] = [:]
    private var eventHandler: (@MainActor @Sendable (TVDiscoveryBackendEvent) -> Void)?

    init(deviceInfoProvider: any SamsungDeviceInfoProviding = SamsungDeviceInfoClient()) {
        self.deviceInfoProvider = deviceInfoProvider
    }

    func start(
        eventHandler: @escaping @MainActor @Sendable (TVDiscoveryBackendEvent) -> Void
    ) {
        stop()
        self.eventHandler = eventHandler

        let browser = NetServiceBrowser()
        browser.delegate = self
        self.browser = browser
        eventHandler(.progress(TVDiscoveryProgress(brand: .samsung, stage: .browsing)))
        guard self.browser === browser else { return }
        browser.searchForServices(ofType: Self.serviceType, inDomain: "local.")
    }

    func stop() {
        let oldBrowser = browser
        let oldServices = Array(services.values)
        let oldOperations = Array(validationTasks.values)
        browser = nil
        services.removeAll()
        validationTasks.removeAll()
        eventHandler = nil
        oldBrowser?.delegate = nil
        oldBrowser?.stop()
        for service in oldServices {
            service.delegate = nil
            service.stop()
        }
        for operation in oldOperations { operation.task.cancel() }
    }

    private func validate(_ service: NetService) {
        let serviceID = ObjectIdentifier(service)
        guard services[serviceID] === service else { return }
        guard
            let metadata = SamsungBonjourMetadata(
                txtRecordData: service.txtRecordData(),
                serviceName: service.name
            ),
            let address = Self.privateIPv4Address(from: service)
        else {
            services[serviceID] = nil
            eventHandler?(.progress(TVDiscoveryProgress(brand: .samsung, stage: .endpointRejected)))
            return
        }
        eventHandler?(.progress(TVDiscoveryProgress(brand: .samsung, stage: .resolved)))
        guard services[serviceID] === service else { return }

        validationTasks[serviceID]?.task.cancel()
        let operationID = UUID()
        let task = Task { [weak self, deviceInfoProvider] in
            defer {
                if self?.validationTasks[serviceID]?.id == operationID {
                    self?.validationTasks[serviceID] = nil
                    self?.services[serviceID] = nil
                }
            }

            do {
                let deviceInfo = try await deviceInfoProvider.fetchDeviceInfo(at: address)
                try Task.checkCancellation()
                guard let self, self.validationTasks[serviceID]?.id == operationID else { return }
                guard deviceInfo.supportsTokenAuthentication else {
                    self.eventHandler?(
                        .progress(TVDiscoveryProgress(brand: .samsung, stage: .endpointRejected)))
                    return
                }

                self.eventHandler?(.found(metadata.candidate(at: address, deviceInfo: deviceInfo)))
            } catch {
                guard !Task.isCancelled, let self, self.validationTasks[serviceID]?.id == operationID else {
                    return
                }
                self.eventHandler?(.progress(TVDiscoveryProgress(brand: .samsung, stage: .endpointRejected)))
            }
        }
        validationTasks[serviceID] = ValidationOperation(id: operationID, task: task)
    }

    static func privateIPv4Address(from service: NetService) -> PrivateIPv4Address? {
        for addressData in service.addresses ?? [] {
            let rawAddress: String? = addressData.withUnsafeBytes { buffer in
                guard
                    let baseAddress = buffer.baseAddress,
                    buffer.count >= MemoryLayout<sockaddr_in>.size
                else { return nil }
                let socketAddress = baseAddress.assumingMemoryBound(to: sockaddr.self)
                guard Int32(socketAddress.pointee.sa_family) == AF_INET else { return nil }

                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                let result = getnameinfo(
                    socketAddress,
                    socklen_t(addressData.count),
                    &host,
                    socklen_t(host.count),
                    nil,
                    0,
                    NI_NUMERICHOST
                )
                guard result == 0 else { return nil }
                let utf8 = host.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
                return String(decoding: utf8, as: UTF8.self)
            }

            if let rawAddress, let address = try? PrivateIPv4Address(rawAddress) {
                return address
            }
        }
        return nil
    }
}

extension SamsungBonjourDiscoveryBackend: NetServiceBrowserDelegate {
    func netServiceBrowser(
        _ browser: NetServiceBrowser,
        didFind service: NetService,
        moreComing: Bool
    ) {
        guard self.browser === browser else { return }
        let serviceID = ObjectIdentifier(service)
        services[serviceID] = service
        eventHandler?(.progress(TVDiscoveryProgress(brand: .samsung, stage: .advertised)))
        guard self.browser === browser, services[serviceID] === service else { return }
        service.delegate = self
        service.resolve(withTimeout: 5)
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didNotSearch errorDict: [String: NSNumber]) {
        guard self.browser === browser else { return }
        let handler = eventHandler
        let code = errorDict[NetService.errorCode]?.intValue
        let stage: TVDiscoveryStage = code == Self.policyDeniedErrorCode ? .permissionDenied : .browserFailed
        stop()
        handler?(.progress(TVDiscoveryProgress(brand: .samsung, stage: stage)))
        handler?(code == Self.policyDeniedErrorCode ? .permissionDenied : .failed)
    }
}

extension SamsungBonjourDiscoveryBackend: NetServiceDelegate {
    func netServiceDidResolveAddress(_ sender: NetService) {
        validate(sender)
    }

    func netService(_ sender: NetService, didNotResolve errorDict: [String: NSNumber]) {
        guard services[ObjectIdentifier(sender)] === sender else { return }
        services[ObjectIdentifier(sender)] = nil
        eventHandler?(.progress(TVDiscoveryProgress(brand: .samsung, stage: .resolutionFailed)))
    }
}

#if DEBUG
    @MainActor
    final class TVDiscoveryFixtureBackend: TVDiscoveryBackend {
        enum Fixture {
            case television
            case televisionAfterAddressChange
            case sonyTelevision
            case vizioTelevision
            case noResults
            case noResultsThenTelevision
            case resolutionFailureThenTelevision
            case advertisementThenTelevision
        }

        private let fixture: Fixture
        private var startCount = 0

        init(fixture: Fixture) {
            self.fixture = fixture
        }

        func start(
            eventHandler: @escaping @MainActor @Sendable (TVDiscoveryBackendEvent) -> Void
        ) {
            startCount += 1
            switch fixture {
            case .television:
                publishTelevision(brand: .samsung, to: eventHandler)
            case .televisionAfterAddressChange:
                publishTelevision(
                    brand: .samsung, addressText: startCount == 1 ? "192.0.2.20" : "192.0.2.21",
                    to: eventHandler)
            case .sonyTelevision:
                publishTelevision(brand: .sony, to: eventHandler)
            case .vizioTelevision:
                publishTelevision(brand: .vizio, to: eventHandler)
            case .noResults:
                eventHandler(.finished)
            case .noResultsThenTelevision:
                if startCount == 1 {
                    eventHandler(.finished)
                } else {
                    publishTelevision(brand: .samsung, to: eventHandler)
                }
            case .resolutionFailureThenTelevision, .advertisementThenTelevision:
                if startCount == 1 {
                    var stages: [TVDiscoveryStage] = [.browsing, .advertised]
                    if case .resolutionFailureThenTelevision = fixture {
                        stages += [.resolutionFailed, .resolutionRetrying]
                    }
                    for stage in stages {
                        eventHandler(.progress(TVDiscoveryProgress(brand: .vizio, stage: stage)))
                    }
                    eventHandler(.finished)
                } else {
                    publishTelevision(brand: .vizio, to: eventHandler)
                }
            }
        }

        func stop() {}

        private func publishTelevision(
            brand: TVBrand,
            addressText: String = "192.0.2.20",
            to eventHandler: @escaping @MainActor @Sendable (TVDiscoveryBackendEvent) -> Void
        ) {
            guard let address = try? PrivateIPv4Address(documentationAddressForTesting: addressText) else {
                eventHandler(.failed)
                return
            }
            let modelName: String
            let controlPort: UInt16?
            switch brand {
            case .samsung:
                modelName = "Q70A"
                controlPort = nil
            case .sony:
                modelName = "Sony BRAVIA"
                controlPort = 6466
            case .vizio:
                modelName = "Vizio SmartCast"
                controlPort = 7345
            }
            eventHandler(
                .found(
                    DiscoveredTV(
                        brand: brand,
                        reportedIdentifier: "synthetic-\(brand.rawValue)-tv",
                        displayName: "Living Room TV",
                        modelName: modelName,
                        address: address,
                        controlPort: controlPort,
                        verifiedDeviceID: brand == .samsung ? "synthetic-samsung-id" : nil
                    )
                )
            )
            eventHandler(.finished)
        }
    }
#endif
