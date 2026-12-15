import SwiftData
import SwiftUI

/// Owns the user-facing flow from first launch through active remote control.
struct HomeView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.scenePhase) private var scenePhase
    @Query(sort: \SavedTV.lastUsedAt, order: .reverse) private var savedTVs: [SavedTV]
    @State private var session: RemoteSessionStore
    @State private var discovery: TVDiscoveryStore
    @State private var networkMonitor: LocalNetworkMonitor
    @State private var isShowingSetup = false
    @State private var isShowingMyTVs = false
    @State private var isShowingSupport = false
    @State private var scenePhaseEvents = ScenePhaseEvents()
    @State private var restoration = SavedTVRestorationCoordinator()
    @State private var selection = SavedTVSelectionCoordinator()
    @State private var addressRecovery = SavedTVAddressRecoveryCoordinator()
    @State private var alert: HomeAlert?
    @State private var pendingWakeAttempt: PendingWakeAttempt?

    private let wakeService: any SamsungTVWaking
    private let savedTargetResolver: @MainActor (SavedTV) -> TVConnectionTarget?

    init(
        session: RemoteSessionStore = RemoteSessionStore(),
        discovery: TVDiscoveryStore = TVDiscoveryStore(),
        networkMonitor: LocalNetworkMonitor = .applicationMonitor(),
        wakeService: any SamsungTVWaking = SamsungWakeOnLANService(),
        savedTargetResolver: @escaping @MainActor (SavedTV) -> TVConnectionTarget? = { $0.connectionTarget }
    ) {
        _session = State(initialValue: session)
        _discovery = State(initialValue: discovery)
        _networkMonitor = State(initialValue: networkMonitor)
        self.wakeService = wakeService
        self.savedTargetResolver = savedTargetResolver
    }

    /// Builds the current saved-TV, restoration, setup, or remote presentation.
    var body: some View {
        NavigationStack {
            if let tv = presentedTV {
                let savedTV = savedTV(for: tv)
                let writeScope = session.writeScope
                RemoteControlView(
                    tvName: displayName(for: tv),
                    modelName: tv.brand.presentedDeviceText(tv.modelName),
                    statusLabel: statusLabel,
                    isConnected: isPresentedTVConnected,
                    powerState: session.observedPowerState,
                    isReconnecting: isAutomaticallyRecovering,
                    isAwaitingApproval: isAwaitingApproval,
                    recoveryActions: session.state.recoveryActions,
                    capabilities: tv.capabilities,
                    canPowerOnTV: canPowerOn(tv, savedTV: savedTV),
                    powerOnWasVerified: savedTV?.hardwareVerifiedCapabilities.contains(.powerOn) == true,
                    powerOnHelpText: powerOnHelpText(for: tv.brand),
                    powerOnFailureText: powerOnFailureText(for: tv.brand),
                    powerOffFailureText: powerOffFailureText(for: tv.brand),
                    convenienceContext: RemoteConvenienceContext(
                        stableDeviceKey: tv.stableDeviceKey, brand: tv.brand
                    ) { request in
                        try await session.convenience(request, expectedDeviceKey: tv.stableDeviceKey)
                    },
                    showTVs: { isShowingMyTVs = true },
                    inputConnectionID: writeScope?.connectionID,
                    submitCommand: { command, lifetime in
                        guard isPresentedTVConnected else { return }
                        session.submitInput(command, lifetime: lifetime, scope: writeScope)
                    }
                ) { command in
                    guard isPresentedTVConnected, session.connectedTV?.stableDeviceKey == tv.stableDeviceKey
                    else { return }
                    do {
                        try await session.send(command, expectedDeviceKey: tv.stableDeviceKey)
                    } catch {
                        // The session projects the protocol failure and reconnect state.
                    }
                } textAction: { input in
                    guard isPresentedTVConnected else {
                        throw TVSelectionError.notConnected
                    }
                    try await session.sendText(input, expectedDeviceKey: tv.stableDeviceKey)
                } powerOnAction: {
                    try await powerOn(tv, savedTV: savedTV)
                } powerOffAction: {
                    guard isPresentedTVConnected else {
                        throw TVSelectionError.notConnected
                    }
                    try await session.powerOffSelectedTV(expectedDeviceKey: tv.stableDeviceKey)
                } retry: {
                    await session.connect(to: tv.connectionTarget)
                } showTVSetup: {
                    isShowingSetup = true
                }
                .id(tv.stableDeviceKey)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) { helpButton }
                }
            } else if restoration.isRestoring {
                restoringState
            } else {
                emptyState
            }
        }
        .tint(HafaTheme.accent)
        .sheet(isPresented: $isShowingSupport) {
            HafaSupportView(session: session)
        }
        .sheet(isPresented: $isShowingSetup) {
            TVSetupView(
                session: session,
                initialAddress:
                    presentedTV?.address.rawValue
                    ?? selectableSavedTVs.first?.lastKnownAddress
                    ?? "",
                initialReportedDeviceID:
                    presentedTV?.reportedDeviceID
                    ?? selectableSavedTVs.first?.reportedDeviceID,
                initialTarget:
                    presentedTV?.connectionTarget
                    ?? selectableSavedTVs.first?.connectionTarget,
                discovery: discovery,
                networkMonitor: networkMonitor
            )
        }
        .sheet(isPresented: $isShowingMyTVs) {
            MyTVsView(
                savedTVs: supportedSavedTVs,
                selectedDeviceKey: selection.selectedDeviceKey,
                connectedDeviceKey: session.connectedTV?.stableDeviceKey,
                isSwitching: selection.isSwitching,
                selectTV: { savedTV in
                    select(savedTV)
                    isShowingMyTVs = false
                },
                addTV: {
                    isShowingMyTVs = false
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(300))
                        guard !Task.isCancelled else { return }
                        isShowingSetup = true
                    }
                },
                forgetTV: { savedTV in
                    try await forget(savedTV)
                }
            )
        }
        .alert(
            alert?.title ?? "Hafa Remote",
            isPresented: Binding(
                get: { alert != nil },
                set: { if !$0 { alert = nil } }
            )
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(alert?.message ?? "")
        }
        .task(id: savedTVRevision) {
            backfillLegacySavedTVsIfNeeded()
            let reconciled = await SavedTVPendingRemovalRecovery.reconcile(
                supportedSavedTVs,
                in: modelContext
            ) { savedTV in
                try await session.removePairingCredential(
                    for: savedTV.lastKnownAddress,
                    reportedDeviceID: savedTV.reportedDeviceID,
                    brand: savedTV.brand
                )
            }
            if !reconciled {
                alert = HomeAlert(
                    title: "TV Removal Pending",
                    message:
                        "Hafa Remote could not finish removing a TV. Open My TVs and try Forget TV again."
                )
            }
            await restoreLastUsedTVIfNeeded()
        }
        .onChange(of: session.state) { _, state in
            switch state {
            case .connected(let tv):
                addressRecovery.cancel()
                saveConnectedTV(tv)
            case .offline:
                recoverSelectedTVAddressIfNeeded()
            case .failed(.timedOut(.connect)), .failed(.savedDeviceIdentityMismatch), .certificateChanged:
                recoverSelectedTVAddressIfNeeded()
            default:
                break
            }
        }
        .onChange(of: networkMonitor.isReachable, initial: true) { _, isReachable in
            guard let isReachable else { return }
            Task {
                await session.networkReachabilityChanged(isReachable: isReachable)
            }
        }
        .onChange(of: isShowingSetup) { _, isShowing in
            if isShowing {
                addressRecovery.cancel()
            } else if session.state == .offline {
                // Setup cancelled recovery; resume it when the saved TV is still offline.
                recoverSelectedTVAddressIfNeeded()
            }
        }
        .onChange(of: scenePhase) { _, phase in
            scenePhaseEvents.continuation.yield(phase)
        }
        .task {
            await scenePhaseEvents.consume(session: session) {
                addressRecovery.cancel()
            }
        }
    }

    private var helpButton: some View {
        Button {
            isShowingSupport = true
        } label: {
            Label("Help", systemImage: "questionmark.circle")
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("homeHelpButton")
    }

    private var emptyState: some View {
        ZStack {
            HafaTheme.canvas
                .ignoresSafeArea()

            GeometryReader { geometry in
                ScrollView {
                    VStack(spacing: 28) {
                        Spacer(minLength: 24)

                        Image(systemName: "tv")
                            .font(.system(size: 50, weight: .medium))
                            .foregroundStyle(HafaTheme.accent)
                            .frame(width: 104, height: 104)
                            .background(HafaTheme.surface, in: RoundedRectangle(cornerRadius: 28))
                            .accessibilityHidden(true)

                        VStack(spacing: 10) {
                            Text("Make yourself at home.")
                                .font(.title2.weight(.semibold))
                                .foregroundStyle(HafaTheme.primaryText)
                                .multilineTextAlignment(.center)

                            Text(
                                "Your TV remote, right here on your iPhone. No account, ads, or subscription."
                            )
                            .font(.body)
                            .foregroundStyle(HafaTheme.secondaryText)
                            .multilineTextAlignment(.center)
                        }

                        Button {
                            isShowingSetup = true
                        } label: {
                            Label("Add TV", systemImage: "plus")
                                .font(.headline)
                                .frame(maxWidth: .infinity)
                                .frame(minHeight: 52)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(HafaTheme.accent)
                        .foregroundStyle(HafaTheme.onAccent)
                        .accessibilityIdentifier("addTVButton")
                        .disabled(restoration.isRestoring)

                        NavigationLink {
                            DemoRemoteView()
                        } label: {
                            Label("Try Without a TV", systemImage: "play.rectangle")
                                .font(.headline)
                                .frame(maxWidth: .infinity)
                                .frame(minHeight: 48)
                        }
                        .buttonStyle(.bordered)
                        .tint(HafaTheme.accent)
                        .accessibilityHint("Opens a clearly labeled simulated remote that contacts no TV.")
                        .accessibilityIdentifier("emptyStateDemoButton")

                        Label("Same home network. Just you and your TV.", systemImage: "wifi")
                            .font(.footnote)
                            .foregroundStyle(HafaTheme.secondaryText)
                            .multilineTextAlignment(.center)

                        Spacer(minLength: 24)
                    }
                    .frame(maxWidth: .infinity, minHeight: geometry.size.height)
                    .padding(.horizontal, 24)
                }
                .scrollBounceBehavior(.basedOnSize)
            }
        }
        .navigationTitle("Hafa Remote")
        .toolbar {
            ToolbarItem(placement: .topBarLeading) { helpButton }
            if !supportedSavedTVs.isEmpty {
                ToolbarItem(placement: .topBarTrailing) {
                    myTVsButton
                }
            }
        }
    }

    private var restoringState: some View {
        let presentation = SavedTVRestorationPresentation(state: session.state)

        return ZStack {
            HafaTheme.canvas
                .ignoresSafeArea()

            VStack(spacing: 18) {
                ProgressView()
                    .controlSize(.large)
                    .tint(HafaTheme.accent)

                Text(presentation.title)
                    .font(.headline)
                    .foregroundStyle(HafaTheme.primaryText)

                if let instruction = presentation.instruction {
                    Text(instruction)
                        .font(.body)
                        .foregroundStyle(HafaTheme.secondaryText)
                        .multilineTextAlignment(.center)
                }

                if let savedTV = selectableSavedTVs.first {
                    Text(savedTV.displayName)
                        .font(.subheadline)
                        .foregroundStyle(HafaTheme.secondaryText)
                }
            }
            .padding(24)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("restoringSavedTVState")
        }
        .navigationTitle("Hafa Remote")
        .toolbar {
            ToolbarItem(placement: .topBarLeading) { helpButton }
        }
    }

    private var statusLabel: String {
        if selection.isSwitching { return "Connecting" }
        if addressRecovery.isRecovering { return "Finding TV…" }
        return switch session.state {
        case .connected:
            isPresentedTVConnected ? "Connected" : "Offline"
        case .pairing:
            "Pairing…"
        case .connecting:
            "Connecting…"
        case .reconnecting:
            "Reconnecting…"
        case .offline:
            "Offline"
        case .denied:
            "Approval denied"
        case .savedPairingRejected:
            "Pairing expired"
        case .certificateChanged:
            "Pairing changed"
        case .unsupported:
            "Unsupported"
        case .failed:
            "Connection issue"
        case .idle:
            "Disconnected"
        }
    }

    private var isAutomaticallyRecovering: Bool {
        if selection.isSwitching || addressRecovery.isRecovering { return true }
        return switch session.state {
        case .pairing, .connecting, .reconnecting:
            true
        default:
            false
        }
    }

    private var isAwaitingApproval: Bool {
        if case .pairing = session.state { return true }
        return false
    }

    private func restoreLastUsedTVIfNeeded() async {
        if selection.selectedDeviceKey == nil {
            selection.selectWithoutConnecting(selectableSavedTVs.first?.stableDeviceKey)
        }
        await restoration.restore(
            from: selectableSavedTVs,
            skipBecauseConnectionWasInitiated: session.hasInitiatedConnection,
            targetForSavedTV: savedTargetResolver
        ) { target in
            await session.connect(to: target)
        }
    }

    private var selectedSavedTV: SavedTV? {
        guard let selectedDeviceKey = selection.selectedDeviceKey else { return nil }
        return selectableSavedTVs.first(where: { $0.stableDeviceKey == selectedDeviceKey })
    }

    private var supportedSavedTVs: [SavedTV] { savedTVs.filter(\.isSupportedInCurrentBuild) }

    private var selectableSavedTVs: [SavedTV] {
        supportedSavedTVs.filter { !$0.pendingCredentialRemoval }
    }

    private var savedTVRevision: String {
        savedTVs
            .map {
                let port = $0.controlPort.map(String.init) ?? "none"
                return "\($0.stableDeviceKey)|\($0.lastKnownAddress)|\(port)|\($0.pendingCredentialRemoval)"
            }
            .sorted()
            .joined(separator: ";")
    }

    private var presentedTV: ConnectedTV? {
        if let selectedSavedTV {
            if session.connectedTV?.stableDeviceKey == selectedSavedTV.stableDeviceKey {
                return session.connectedTV
            }
            return selectedSavedTV.rememberedTV
        }
        return session.lastConnectedTV.flatMap { TVDistributionPolicy.current.permits($0.brand) ? $0 : nil }
    }

    private var isPresentedTVConnected: Bool {
        guard let presentedTV else { return false }
        return session.connectedTV?.stableDeviceKey == presentedTV.stableDeviceKey
    }

    private var myTVsButton: some View {
        Button("My TVs") {
            isShowingMyTVs = true
        }
        .accessibilityHint("Shows saved TVs, rooms, editing, and Add TV")
        .accessibilityIdentifier("myTVsButton")
    }

    private func select(_ savedTV: SavedTV) {
        guard savedTV.isSupportedInCurrentBuild else { return }
        guard let target = savedTV.connectionTarget else {
            alert = HomeAlert(
                title: "Can't Connect",
                message:
                    "Hafa Remote no longer has a valid network address for \(savedTV.displayName). Add it again while the TV is on."
            )
            return
        }
        guard savedTV.stableDeviceKey != selection.selectedDeviceKey || !isPresentedTVConnected
        else { return }

        addressRecovery.cancel()
        selection.select(
            deviceKey: savedTV.stableDeviceKey,
            target: target,
            disconnect: {
                await session.disconnect(clearRememberedTV: false)
            },
            connect: { target in
                await session.connect(to: target)
            }
        )
    }

    /// Treats a remembered IP as a cache and silently follows the same TV after DHCP changes.
    private func recoverSelectedTVAddressIfNeeded() {
        guard scenePhase == .active, !isShowingSetup,
            let savedTV = selectedSavedTV, let cachedTarget = savedTV.connectionTarget
        else {
            return
        }
        let expectedDeviceKey = savedTV.stableDeviceKey
        addressRecovery.recover(
            stableDeviceKey: expectedDeviceKey,
            cachedTarget: cachedTarget,
            canRecover: {
                scenePhase == .active && !isShowingSetup
                    && selection.selectedDeviceKey == expectedDeviceKey
            },
            connect: { target in
                guard scenePhase == .active, !isShowingSetup,
                    selection.selectedDeviceKey == expectedDeviceKey
                else { return }
                await session.connect(to: target)
            }
        )
    }

    /// Removes a saved TV while disrupting the active session only when that TV owns it.
    private func forget(_ savedTV: SavedTV) async throws {
        guard savedTV.isSupportedInCurrentBuild else { throw TVSessionDriverError.unsupportedBrand }
        let removedKey = savedTV.stableDeviceKey
        let remainingTVs = selectableSavedTVs.filter { $0.stableDeviceKey != removedKey }
        let selectedBeforeRemoval = selectedSavedTV
        let affectsActiveSession =
            selectedBeforeRemoval?.stableDeviceKey == removedKey
            || session.connectedTV?.stableDeviceKey == removedKey
        let reconnectTV =
            affectsActiveSession
            ? remainingTVs.first(where: { $0.connectionTarget != nil }) : selectedBeforeRemoval
        let replacementDeviceKey = reconnectTV?.stableDeviceKey
        let reconnectTarget = reconnectTV?.connectionTarget
        savedTV.pendingCredentialRemoval = true
        do {
            try modelContext.save()
        } catch {
            modelContext.rollback()
            throw error
        }

        // Stop the TV's own recovery and session first so neither an address
        // search nor an in-flight reconnect can pair it again after removal.
        if affectsActiveSession {
            selection.invalidatePendingWork()
            addressRecovery.cancel()
            await session.disconnect()
        }
        try await session.removePairingCredential(
            for: savedTV.lastKnownAddress,
            reportedDeviceID: savedTV.reportedDeviceID,
            brand: savedTV.brand
        )

        modelContext.delete(savedTV)
        do {
            try modelContext.save()
        } catch {
            modelContext.rollback()
            throw error
        }

        TVConveniencePreferences.shared.forget(stableDeviceKey: removedKey)
        selection.removeSelection(
            for: removedKey,
            replacementDeviceKey: replacementDeviceKey
        )
        if affectsActiveSession, let target = reconnectTarget {
            await session.connect(to: target)
        }
    }

    private func displayName(for tv: ConnectedTV) -> String {
        savedTV(for: tv)?.displayName ?? tv.brand.defaultDeviceName
    }

    private func savedTV(for tv: ConnectedTV) -> SavedTV? {
        savedTVs.first(where: { $0.stableDeviceKey == tv.stableDeviceKey })
    }

    private func wakeMACAddress(
        for tv: ConnectedTV,
        savedTV: SavedTV?
    ) -> TVMACAddress? {
        guard tv.isEligibleForSamsungWake else { return nil }
        return tv.macAddress ?? savedTV?.validatedMACAddress
    }

    private func canPowerOn(_ tv: ConnectedTV, savedTV: SavedTV?) -> Bool {
        switch tv.brand {
        case .samsung:
            wakeMACAddress(for: tv, savedTV: savedTV) != nil
        case .sony, .vizio:
            savedTV?.connectionTarget != nil && tv.capabilities.contains(.powerOn)
        }
    }

    private func powerOnHelpText(for brand: TVBrand) -> String {
        switch brand {
        case .samsung:
            "Requires Power On With Mobile in the TV's Network settings."
        case .sony:
            "Requires Remote Start or network standby in the Sony TV's settings."
        case .vizio:
            "Requires Quick Start mode in the Vizio TV's System settings."
        }
    }

    private func powerOnFailureText(for brand: TVBrand) -> String {
        "\(brand.tvSubject) did not respond. Confirm the iPhone and TV use the same Wi-Fi, enable \(powerOnSettingName(for: brand)), then try again."
    }

    /// Describes an undelivered power-off action without guessing which layer rejected it.
    private func powerOffFailureText(for brand: TVBrand) -> String {
        "Hafa Remote could not deliver power off to \(brand.tvPhrase). Confirm it is still connected, then try again."
    }

    private func powerOnSettingName(for brand: TVBrand) -> String {
        switch brand {
        case .samsung:
            "Power On With Mobile"
        case .sony:
            "Remote Start or network standby"
        case .vizio:
            "Quick Start mode"
        }
    }

    private func powerOn(_ tv: ConnectedTV, savedTV: SavedTV?) async throws {
        let ownershipRevision = selection.revision
        try verifyPowerOwnership(tv, revision: ownershipRevision)
        switch tv.brand {
        case .samsung:
            try await wake(tv, savedTV: savedTV)
        case .sony, .vizio:
            guard let target = savedTV?.connectionTarget else {
                throw TVSelectionError.notConnected
            }
            if !isPresentedTVConnected {
                let key = tv.stableDeviceKey
                _ = try await session.connectAndWait(to: target, timeout: .seconds(30)) { [selection] in
                    selection.selectedDeviceKey == key && selection.revision == ownershipRevision
                }
            }
            try verifyPowerOwnership(tv, revision: ownershipRevision)
            try await session.send(.powerOn, expectedDeviceKey: tv.stableDeviceKey)
            try verifyPowerOwnership(tv, revision: ownershipRevision)
            await session.refreshObservation()
        }
    }

    private func wake(_ tv: ConnectedTV, savedTV: SavedTV?) async throws {
        let ownershipRevision = selection.revision
        try verifyPowerOwnership(tv, revision: ownershipRevision)
        guard let macAddress = wakeMACAddress(for: tv, savedTV: savedTV) else {
            session.recordWakeUnavailable(
                for: tv.stableDeviceKey, collection: session.diagnostics.captureCollection())
            throw TVMACAddressError.invalid
        }

        let diagnosticCollection = session.recordWakeRequested(for: tv.stableDeviceKey)
        let target = savedTV?.connectionTarget ?? tv.connectionTarget
        let attempt = PendingWakeAttempt(stableDeviceKey: tv.stableDeviceKey)
        pendingWakeAttempt = attempt
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(30))
            guard pendingWakeAttempt?.id == attempt.id else { return }
            pendingWakeAttempt = nil
        }

        do {
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask {
                    try await verifyPowerOwnership(tv, revision: ownershipRevision)
                    try await wakeService.wake(macAddress, at: tv.address)
                    try await Task.sleep(for: .seconds(2))
                    try await verifyPowerOwnership(tv, revision: ownershipRevision)
                    _ = try await session.connectAndWait(
                        to: target,
                        timeout: .seconds(30),
                        isStillSelected: { [selection] in
                            selection.selectedDeviceKey == tv.stableDeviceKey
                                && selection.revision == ownershipRevision
                        }
                    )
                }
                group.addTask {
                    try await Task.sleep(for: .seconds(30))
                    throw RemoteSessionControllerError.timedOut(.connect)
                }

                _ = try await group.next()
                group.cancelAll()
            }
        } catch {
            if pendingWakeAttempt?.id == attempt.id {
                pendingWakeAttempt = nil
            }
            if !(error is CancellationError) {
                session.recordWakeUnavailable(for: tv.stableDeviceKey, collection: diagnosticCollection)
            }
            throw error
        }
    }

    private func verifyPowerOwnership(_ television: ConnectedTV, revision: Int) throws {
        try Task.checkCancellation()
        guard scenePhase == .active, selection.revision == revision,
            selection.selectedDeviceKey == television.stableDeviceKey,
            session.connectedTV == nil || session.connectedTV?.stableDeviceKey == television.stableDeviceKey
        else { throw CancellationError() }
    }

    private func saveConnectedTV(_ tv: ConnectedTV) {
        selection.markConnected(tv.stableDeviceKey)
        let now = Date.now
        // Reconnecting proves transport reachability, not a successful hardware wake.
        // Hardware verification is recorded only from the separate acceptance matrix.
        let wakeWasJustVerified = false
        if let saved = savedTVs.first(where: { $0.stableDeviceKey == tv.stableDeviceKey }) {
            saved.recordConnection(
                to: tv,
                at: now,
                wakeWasJustVerified: wakeWasJustVerified
            )
        } else {
            let canPersistWakeMetadata = tv.networkConnection == .wireless
            modelContext.insert(
                SavedTV(
                    brand: tv.brand,
                    reportedDeviceID: tv.reportedDeviceID,
                    displayName: tv.displayName.map(tv.brand.presentedDeviceText)
                        ?? tv.brand.defaultDeviceName,
                    modelName: tv.modelName,
                    firmwareVersion: tv.firmwareVersion,
                    lastKnownAddress: tv.address.rawValue,
                    controlPort: tv.controlPort,
                    discoveryIdentifier: tv.discoveryIdentifier,
                    macAddress: canPersistWakeMetadata ? tv.macAddress?.persistedValue : nil,
                    wakeWasVerified: canPersistWakeMetadata && wakeWasJustVerified,
                    capabilities: tv.capabilities,
                    capabilityEvidence: tv.capabilityEvidence,
                    lastSeenAt: now,
                    lastUsedAt: now
                )
            )
        }

        if pendingWakeAttempt?.matches(tv) == true, tv.powerState == .on {
            pendingWakeAttempt = nil
        }

        do {
            try modelContext.save()
        } catch {
            alert = HomeAlert(
                title: "TV Not Saved",
                message:
                    "The TV is connected, but Hafa Remote could not remember it for the next launch."
            )
        }
    }

    private func backfillLegacySavedTVsIfNeeded() {
        let recordsNeedingBackfill = supportedSavedTVs.filter { $0.stableDeviceID == nil }
        guard !recordsNeedingBackfill.isEmpty else { return }
        SavedTVLegacyIdentityMigration.apply(to: supportedSavedTVs, in: modelContext)
        do {
            try modelContext.save()
        } catch {
            alert = HomeAlert(
                title: "TV Not Saved",
                message:
                    "Hafa Remote could not finish updating a saved TV. Reconnect it to keep it available."
            )
        }
    }
}

@MainActor
enum SavedTVPendingRemovalRecovery {
    /// Finishes durable pending deletions and leaves failed records visible for retry.
    static func reconcile(
        _ savedTVs: [SavedTV],
        in modelContext: ModelContext,
        removeCredential: @MainActor (SavedTV) async throws -> Void
    ) async -> Bool {
        var allSucceeded = true
        for savedTV in savedTVs where savedTV.pendingCredentialRemoval {
            do {
                try await removeCredential(savedTV)
                modelContext.delete(savedTV)
                try modelContext.save()
            } catch {
                modelContext.rollback()
                allSucceeded = false
            }
        }
        return allSucceeded
    }
}

private struct MyTVsView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext

    let savedTVs: [SavedTV]
    let selectedDeviceKey: String?
    let connectedDeviceKey: String?
    let isSwitching: Bool
    let selectTV: @MainActor (SavedTV) -> Void
    let addTV: @MainActor () -> Void
    let forgetTV: @MainActor (SavedTV) async throws -> Void

    @State private var editRequest: SavedTVEditRequest?
    @State private var activeAlert: MyTVsAlert?
    @State private var forgettingDeviceKey: String?
    @State private var isShowingSupport = false

    /// Builds a local, account-free library for every previously paired TV.
    var body: some View {
        NavigationStack {
            ZStack {
                HafaTheme.canvas
                    .ignoresSafeArea()

                List {
                    Section {
                        ForEach(savedTVs, id: \.stableDeviceKey) { savedTV in
                            savedTVRow(savedTV)
                        }
                    } header: {
                        Text("Saved TVs")
                    } footer: {
                        Text(
                            "Saved only on this iPhone. Pairing credentials stay protected in Keychain."
                        )
                    }

                    Section("Quick Access") {
                        Button {
                            isShowingSupport = true
                        } label: {
                            Label {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text("Add to Control Center")
                                        .foregroundStyle(HafaTheme.primaryText)
                                    Text("Open your remote from anywhere on this iPhone")
                                        .font(.caption)
                                        .foregroundStyle(HafaTheme.secondaryText)
                                }
                            } icon: {
                                Image(systemName: "switch.2")
                                    .foregroundStyle(HafaTheme.accent)
                            }
                        }
                        .frame(minHeight: 44)
                        .accessibilityLabel("Add Hafa Remote to Control Center")
                        .accessibilityHint("Shows setup instructions")
                        .accessibilityIdentifier("controlCenterHelpButton")
                    }

                    Section("Help & Privacy") {
                        Button("About Hafa Remote", systemImage: "info.circle") {
                            isShowingSupport = true
                        }
                        .frame(minHeight: 44)
                        .accessibilityIdentifier("aboutHafaRemoteButton")
                    }
                }
                .scrollContentBackground(.hidden)
            }
            .navigationTitle("My TVs")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") {
                        dismiss()
                    }
                }
            }
            .safeAreaInset(edge: .bottom) {
                Button {
                    addTV()
                } label: {
                    Label("Add TV", systemImage: "plus")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .frame(minHeight: 52)
                }
                .buttonStyle(.borderedProminent)
                .tint(HafaTheme.accent)
                .foregroundStyle(HafaTheme.onAccent)
                .accessibilityIdentifier("addTVFromLibraryButton")
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
                .background(.ultraThinMaterial)
            }
        }
        .sheet(item: $editRequest) { request in
            SavedTVEditor(savedTV: request.savedTV) { displayName, roomName in
                try saveEdits(
                    for: request.savedTV,
                    displayName: displayName,
                    roomName: roomName
                )
            }
        }
        .sheet(isPresented: $isShowingSupport) {
            HafaRemoteHelpView(startsWithControlCenter: true)
        }
        .alert(item: $activeAlert) { alert in
            switch alert.kind {
            case .confirmForget(let savedTV):
                Alert(
                    title: Text("Forget \(savedTV.displayName)?"),
                    message: Text(
                        "This removes the saved TV and its pairing credential from this iPhone."
                    ),
                    primaryButton: .destructive(Text("Forget")) {
                        forget(savedTV)
                    },
                    secondaryButton: .cancel()
                )
            case .error(let message):
                Alert(
                    title: Text("Couldn’t Update My TVs"),
                    message: Text(message),
                    dismissButton: .cancel(Text("OK"))
                )
            }
        }
    }

    /// Builds one selectable TV row with visible state and secondary management actions.
    private func savedTVRow(_ savedTV: SavedTV) -> some View {
        let isSelected = savedTV.stableDeviceKey == selectedDeviceKey
        let isConnected = savedTV.stableDeviceKey == connectedDeviceKey
        let isForgetting = savedTV.stableDeviceKey == forgettingDeviceKey

        return HStack(spacing: 12) {
            Button {
                selectTV(savedTV)
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "tv")
                        .font(.title3)
                        .foregroundStyle(HafaTheme.accent)
                        .frame(width: 36, height: 36)
                        .background(HafaTheme.accent.opacity(0.12), in: Circle())

                    VStack(alignment: .leading, spacing: 4) {
                        Text(savedTV.displayName)
                            .font(.headline)
                            .foregroundStyle(HafaTheme.primaryText)
                            .lineLimit(1)

                        Text(savedTVDetail(savedTV))
                            .font(.caption2)
                            .foregroundStyle(HafaTheme.secondaryText)
                            .lineLimit(2)
                    }

                    Spacer(minLength: 8)

                    if isForgetting {
                        ProgressView()
                            .tint(HafaTheme.accent)
                    } else if isConnected {
                        Label("Connected", systemImage: "checkmark.circle.fill")
                            .labelStyle(.iconOnly)
                            .foregroundStyle(HafaTheme.accent)
                            .accessibilityLabel("Connected")
                    } else if isSelected && isSwitching {
                        ProgressView()
                            .tint(HafaTheme.accent)
                            .accessibilityLabel("Connecting")
                    } else if isSelected {
                        Image(systemName: "checkmark")
                            .foregroundStyle(HafaTheme.accent)
                            .accessibilityLabel("Selected")
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .frame(minHeight: 44)
            .disabled(isForgetting || savedTV.pendingCredentialRemoval)
            .accessibilityAddTraits(isSelected ? .isSelected : [])
            .accessibilityIdentifier("myTVRow-\(savedTV.stableDeviceKey)")

            Menu {
                if !savedTV.pendingCredentialRemoval {
                    Button("Edit Name & Room", systemImage: "pencil") {
                        editRequest = SavedTVEditRequest(savedTV: savedTV)
                    }
                    .accessibilityIdentifier("editMyTV-\(savedTV.stableDeviceKey)")
                }

                Button(
                    savedTV.pendingCredentialRemoval ? "Retry Forget" : "Forget TV",
                    systemImage: "trash",
                    role: .destructive
                ) {
                    activeAlert = MyTVsAlert(kind: .confirmForget(savedTV))
                }
                .accessibilityIdentifier("forgetMyTV-\(savedTV.stableDeviceKey)")
            } label: {
                Image(systemName: "ellipsis")
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .disabled(isForgetting)
            .accessibilityLabel("Manage \(savedTV.displayName)")
            .accessibilityIdentifier("manageMyTV-\(savedTV.stableDeviceKey)")
        }
        .listRowBackground(HafaTheme.surface)
    }

    /// Combines optional room context with stable brand and model details.
    private func savedTVDetail(_ savedTV: SavedTV) -> String {
        let device = savedTV.brand.detail(model: savedTV.modelName)
        let detail: String
        if let roomName = savedTV.roomName, !roomName.isEmpty {
            detail = "\(roomName) · \(device)"
        } else {
            detail = device
        }
        return savedTV.pendingCredentialRemoval ? "Removal pending · \(detail)" : detail
    }

    /// Persists user-facing labels while restoring the prior values if storage fails.
    private func saveEdits(
        for savedTV: SavedTV,
        displayName: String,
        roomName: String?
    ) throws {
        let previousDisplayName = savedTV.displayName
        let previousRoomName = savedTV.roomName
        savedTV.displayName = displayName
        savedTV.roomName = roomName
        do {
            try modelContext.save()
        } catch {
            savedTV.displayName = previousDisplayName
            savedTV.roomName = previousRoomName
            throw error
        }
    }

    /// Removes one TV and keeps the sheet responsive during credential deletion.
    private func forget(_ savedTV: SavedTV) {
        guard forgettingDeviceKey == nil else { return }
        let deviceKey = savedTV.stableDeviceKey
        forgettingDeviceKey = deviceKey
        Task { @MainActor in
            defer {
                if forgettingDeviceKey == deviceKey {
                    forgettingDeviceKey = nil
                }
            }
            do {
                try await forgetTV(savedTV)
            } catch is CancellationError {
                return
            } catch {
                activeAlert = MyTVsAlert(
                    kind: .error(
                        "The TV or its saved pairing could not be removed from this iPhone. Try again."
                    )
                )
            }
        }
    }
}

struct HafaRemoteHelpView: View {
    @Environment(\.dismiss) private var dismiss
    var startsWithControlCenter = false

    var body: some View {
        NavigationStack {
            List {
                if !startsWithControlCenter {
                    pairingHelp
                }
                controlCenterHelp

                Section("Why It’s Safe") {
                    Label("The control only opens Hafa Remote.", systemImage: "arrow.up.forward.app")
                    Label("TV credentials stay in this app’s Keychain.", systemImage: "key.fill")
                    Label("Commands stay on your local network.", systemImage: "wifi")
                }

                Section("About") {
                    LabeledContent("Version", value: appVersion)
                    LabeledContent("TV support", value: TVBuildFlavor.compiled.supportTitle)
                        .accessibilityIdentifier("aboutTVBuildSupport")
                    Text(TVBuildFlavor.compiled.supportDescription)
                    Text("No account, cloud sync, ads, tracking, or subscription.")
                    Link(
                        "Support",
                        destination: URL(string: "https://shimizu-technology.com/hafa-remote/support")!
                    )
                    Link(
                        "Privacy Policy",
                        destination: URL(string: "https://shimizu-technology.com/hafa-remote/privacy")!
                    )
                }
                if startsWithControlCenter {
                    pairingHelp
                }
            }
            .scrollContentBackground(.hidden)
            .background(HafaTheme.canvas)
            .tint(HafaTheme.accent)
            .navigationTitle("Help & About")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        dismiss()
                    }
                    .accessibilityIdentifier("tvHelpDoneButton")
                }
            }
        }
        .tint(HafaTheme.accent)
    }

    private var pairingHelp: some View {
        Group {
            Section("Connect your TV") {
                Label("Turn on your TV with its physical remote.", systemImage: "power")
                Label(
                    "Connect this iPhone to home Wi-Fi. Your TV can use Wi-Fi or Ethernet on the same network.",
                    systemImage: "wifi"
                )
                Text(
                    "Guest Wi-Fi and router device isolation can prevent the iPhone and TV from finding each other."
                )
                .foregroundStyle(HafaTheme.secondaryText)
            }
            Section(TVBuildFlavor.compiled == .samsungPublic ? "Pairing" : "Pairing by brand") {
                #if HAFA_PUBLIC_BUILD
                    Text("Choose Allow when the TV asks to approve Hafa Remote.")
                        .foregroundStyle(HafaTheme.secondaryText)
                #else
                    LabeledContent("Samsung") {
                        Text("Choose Allow when the TV asks to approve Hafa Remote.")
                            .foregroundStyle(HafaTheme.secondaryText)
                    }
                #endif
                #if !HAFA_PUBLIC_BUILD
                    LabeledContent("Sony") {
                        Text("Enter the six-character code shown on the TV.")
                            .foregroundStyle(HafaTheme.secondaryText)
                    }
                    LabeledContent("Vizio") {
                        Text("Enter the four-digit PIN shown on the TV.")
                            .foregroundStyle(HafaTheme.secondaryText)
                    }
                #endif
                Text("Local pairing varies by model. A brand name alone does not guarantee compatibility.")
                    .font(.footnote)
                    .foregroundStyle(HafaTheme.secondaryText)
            }
            Section("If your TV is missing") {
                Text("Check the TV is on, allow Local Network access in iPhone Settings, then scan again.")
                Text(
                    "If the TV is asleep, use its physical remote. Network power on depends on the TV and its standby settings."
                )
                .foregroundStyle(HafaTheme.secondaryText)
            }
        }
    }

    private var controlCenterHelp: some View {
        Section {
            helpStep(1, "Open Control Center, then touch and hold an empty area.")
            helpStep(2, "Tap Add a Control and search for Hafa Remote.")
            helpStep(3, "Add the control. Tap it whenever you want your remote.")
        } header: {
            Text("Control Center")
        } footer: {
            Text(
                "iOS controls the layout. Hafa Remote cannot add or rearrange the control for you."
            )
        }
    }

    private var appVersion: String {
        let version =
            Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString")
            as? String ?? "—"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "—"
        return "\(version) (\(build))"
    }

    private func helpStep(_ number: Int, _ instruction: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text("\(number)")
                .font(.caption.weight(.bold).monospacedDigit())
                .foregroundStyle(HafaTheme.onAccent)
                .frame(width: 28, height: 28)
                .background(HafaTheme.accent, in: Circle())
                .accessibilityHidden(true)
            Text(instruction)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Step \(number). \(instruction)")
    }
}

private struct SavedTVEditRequest: Identifiable {
    let id = UUID()
    let savedTV: SavedTV
}

private struct MyTVsAlert: Identifiable {
    enum Kind {
        case confirmForget(SavedTV)
        case error(String)
    }

    let id = UUID()
    let kind: Kind
}

private struct SavedTVEditor: View {
    @Environment(\.dismiss) private var dismiss

    let savedTV: SavedTV
    let save: @MainActor (String, String?) throws -> Void

    @State private var displayName: String
    @State private var roomName: String
    @State private var errorMessage: String?

    /// Starts the editor with the TV's current local labels.
    init(
        savedTV: SavedTV,
        save: @escaping @MainActor (String, String?) throws -> Void
    ) {
        self.savedTV = savedTV
        self.save = save
        _displayName = State(initialValue: savedTV.displayName)
        _roomName = State(initialValue: savedTV.roomName ?? "")
    }

    private var normalizedDisplayName: String {
        displayName.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var normalizedRoomName: String? {
        let roomName = roomName.trimmingCharacters(in: .whitespacesAndNewlines)
        return roomName.isEmpty ? nil : roomName
    }

    private var canSave: Bool {
        !normalizedDisplayName.isEmpty
            && normalizedDisplayName.count <= 80
            && (normalizedRoomName?.count ?? 0) <= 40
            && !displayName.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
            && !roomName.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }

    /// Builds a short, native edit form with no account or network dependency.
    var body: some View {
        NavigationStack {
            Form {
                Section("TV Name") {
                    TextField("Living Room TV", text: $displayName)
                        .textInputAutocapitalization(.words)
                        .accessibilityIdentifier("savedTVNameField")
                    Text("\(displayName.count)/80")
                        .font(.caption)
                        .foregroundStyle(HafaTheme.secondaryText)
                }

                Section("Room (Optional)") {
                    TextField("Living Room", text: $roomName)
                        .textInputAutocapitalization(.words)
                        .accessibilityIdentifier("savedTVRoomField")
                    Text("\(roomName.count)/40")
                        .font(.caption)
                        .foregroundStyle(HafaTheme.secondaryText)
                }

                Section("Device") {
                    if let brandName = savedTV.brand.presentedName {
                        LabeledContent("Brand", value: brandName)
                    }
                    LabeledContent("Model", value: savedTV.brand.presentedDeviceText(savedTV.modelName))
                }
            }
            .navigationTitle("Edit TV")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        saveEdits()
                    }
                    .disabled(!canSave)
                    .accessibilityIdentifier("saveTVEditsButton")
                }
            }
        }
        .alert(
            "Couldn’t Save TV",
            isPresented: Binding(
                get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } }
            )
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
    }

    /// Validates and persists the local display metadata before dismissing.
    private func saveEdits() {
        guard canSave else { return }
        do {
            try save(normalizedDisplayName, normalizedRoomName)
            dismiss()
        } catch {
            errorMessage = "Hafa Remote could not save these changes. Try again."
        }
    }
}

private struct HomeAlert {
    let title: String
    let message: String
}

enum TVSelectionError: Error {
    case notConnected
}

@MainActor
@Observable
final class SavedTVSelectionCoordinator {
    private(set) var selectedDeviceKey: String?
    private(set) var isSwitching = false
    private(set) var revision = 0
    private var operationID: UUID?
    private nonisolated let taskHolder = SavedTVSelectionTaskHolder()

    func selectWithoutConnecting(_ deviceKey: String?) {
        guard selectedDeviceKey == nil else { return }
        revision &+= 1
        selectedDeviceKey = deviceKey
    }

    func markConnected(_ deviceKey: String) {
        if selectedDeviceKey != deviceKey { revision &+= 1 }
        selectedDeviceKey = deviceKey
        isSwitching = false
        operationID = nil
        taskHolder.cancel()
    }

    /// Invalidates in-flight selection, wake and power work for the current selection
    /// without changing which TV is selected.
    func invalidatePendingWork() {
        revision &+= 1
        taskHolder.cancel()
        isSwitching = false
        operationID = nil
    }

    /// Clears a removed selection and optionally promotes a remaining saved TV.
    func removeSelection(for deviceKey: String, replacementDeviceKey: String?) {
        guard selectedDeviceKey == deviceKey else { return }
        revision &+= 1
        taskHolder.cancel()
        selectedDeviceKey = replacementDeviceKey
        isSwitching = false
        operationID = nil
    }

    func select(
        deviceKey: String,
        target: TVConnectionTarget,
        disconnect: @escaping @MainActor () async -> Void,
        connect: @escaping @MainActor (TVConnectionTarget) async -> Void
    ) {
        taskHolder.cancel()
        let operationID = UUID()
        self.operationID = operationID
        revision &+= 1
        selectedDeviceKey = deviceKey
        isSwitching = true
        taskHolder.install(
            Task { @MainActor [weak self] in
                await disconnect()
                guard !Task.isCancelled, self?.operationID == operationID else { return }
                await connect(target)
                guard !Task.isCancelled, self?.operationID == operationID else { return }
                self?.isSwitching = false
                self?.operationID = nil
            })
    }
}

private final class SavedTVSelectionTaskHolder: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<Void, Never>?

    func install(_ task: Task<Void, Never>) {
        lock.lock()
        self.task = task
        lock.unlock()
    }

    func cancel() {
        lock.lock()
        let task = task
        self.task = nil
        lock.unlock()
        task?.cancel()
    }

    deinit {
        cancel()
    }
}

struct PendingWakeAttempt: Equatable {
    let id = UUID()
    let stableDeviceKey: String

    func matches(_ tv: ConnectedTV) -> Bool {
        stableDeviceKey == tv.stableDeviceKey
    }
}

struct SavedTVRestorationPresentation: Equatable {
    let title: String
    let instruction: String?

    init(state: RemoteSessionState) {
        if case .pairing = state {
            title = "Approve Hafa Remote on your TV"
            instruction = "Follow the approval prompt on your TV to finish connecting."
        } else {
            title = "Connecting to your TV…"
            instruction = nil
        }
    }
}

@MainActor
@Observable
final class SavedTVRestorationCoordinator {
    private(set) var isRestoring = false
    private var didAttempt = false

    func restore(
        from savedTVs: [SavedTV],
        skipBecauseConnectionWasInitiated: Bool = false,
        targetForSavedTV: @MainActor (SavedTV) -> TVConnectionTarget? = { $0.connectionTarget },
        connect: @MainActor (TVConnectionTarget) async throws -> Void
    ) async {
        guard !didAttempt else { return }
        if skipBecauseConnectionWasInitiated {
            didAttempt = true
            return
        }
        guard let savedTV = savedTVs.first, let target = targetForSavedTV(savedTV) else { return }
        didAttempt = true

        isRestoring = true
        defer { isRestoring = false }
        try? await connect(target)
    }
}

@MainActor
@Observable
final class SavedTVAddressRecoveryCoordinator {
    private(set) var isRecovering = false
    private let discovery: TVDiscoveryStore
    private var operationID: UUID?
    private nonisolated let taskHolder = SavedTVSelectionTaskHolder()

    private let resolveUnaliasedTarget:
        @MainActor @Sendable ([TVConnectionTarget], TVConnectionTarget) async -> TVConnectionTarget?

    init(
        discovery: TVDiscoveryStore = TVDiscoveryStore(),
        resolveUnaliasedTarget:
            @escaping @MainActor @Sendable (
                [TVConnectionTarget], TVConnectionTarget
            ) async -> TVConnectionTarget? = { candidates, saved in
                #if HAFA_PUBLIC_BUILD
                    return nil
                #else
                    return await VizioSavedTVDiscoveryResolver().resolve(
                        candidates: candidates, savedTarget: saved)
                #endif
            }
    ) {
        self.discovery = discovery
        self.resolveUnaliasedTarget = resolveUnaliasedTarget
    }

    func recover(
        stableDeviceKey: String,
        cachedTarget: TVConnectionTarget,
        canRecover: @escaping @MainActor @Sendable () -> Bool = { true },
        connect: @escaping @MainActor (TVConnectionTarget) async -> Void
    ) {
        guard operationID == nil, canRecover() else { return }
        let operationID = UUID()
        self.operationID = operationID
        isRecovering = true
        taskHolder.install(
            Task { @MainActor [weak self] in
                guard let self else { return }
                defer {
                    if self.operationID == operationID {
                        self.operationID = nil
                        self.isRecovering = false
                    }
                }
                guard !Task.isCancelled, canRecover() else { return }
                var candidate = await discovery.findDevice(
                    stableDeviceKey: cachedTarget.discoveryIdentifier == nil
                        ? stableDeviceKey : cachedTarget.discoveryDeviceKey,
                    expectedSavedDeviceID: cachedTarget.expectedSavedDeviceID
                )
                guard !Task.isCancelled, self.operationID == operationID, canRecover() else { return }
                if candidate == nil, cachedTarget.brand == .vizio, cachedTarget.discoveryIdentifier == nil {
                    candidate = await resolveUnaliasedTarget(
                        discovery.televisions.map(\.connectionTarget), cachedTarget)
                }
                let target = candidate?.expectingSavedIdentity(cachedTarget.expectedSavedDeviceID)
                guard !Task.isCancelled, self.operationID == operationID, canRecover() else { return }
                self.operationID = nil
                self.isRecovering = false
                guard let target,
                    target.address != cachedTarget.address || target.controlPort != cachedTarget.controlPort
                else { return }
                await connect(target)
            }
        )
    }

    func cancel() {
        operationID = nil
        isRecovering = false
        taskHolder.cancel()
        discovery.stop()
    }
}

struct ScenePhaseEvents {
    private let stream: AsyncStream<ScenePhase>
    let continuation: AsyncStream<ScenePhase>.Continuation

    init() {
        (stream, continuation) = AsyncStream.makeStream()
    }

    @MainActor
    func consume(session: RemoteSessionStore, onBackground: () -> Void) async {
        for await phase in stream {
            guard !Task.isCancelled else { return }
            switch phase {
            case .background:
                onBackground()
                await session.applicationDidEnterBackground()
            case .active:
                await session.applicationWillEnterForeground()
            case .inactive:
                break
            @unknown default:
                break
            }
        }
    }
}

#Preview {
    HomeView()
        .modelContainer(for: SavedTV.self, inMemory: true)
}
