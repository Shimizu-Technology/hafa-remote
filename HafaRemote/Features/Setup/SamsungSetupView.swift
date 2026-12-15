import SwiftData
import SwiftUI
import UIKit

struct TVSetupView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @Environment(\.accessibilityReduceMotion) private var accessibilityReduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @Query private var savedTVs: [SavedTV]
    @State private var discovery: TVDiscoveryStore
    @State private var networkMonitor: LocalNetworkMonitor
    @State private var discoveryLifecycle = TVSetupDiscoveryLifecycle()
    @State private var isDiscoveryForeground = true
    @State private var hasAttemptedSetupConnection = false
    @State private var discoveryCollection: DiagnosticCollectionToken?
    @State private var address = ""
    @State private var manualBrand: TVBrand = .samsung
    @State private var usesLegacyVizioConnection = false
    @State private var manualFailure: String?
    @State private var selectedTV: DiscoveredTV?
    @State private var ambiguousCandidate: DiscoveredTV?
    @State private var ambiguousSavedTVs: [SavedTV] = []
    @State private var isChoosingSavedTV = false
    @State private var selectedBrand: TVBrand?
    @State private var selectedTarget: TVConnectionTarget?
    @State private var isShowingManualSetup = false
    @State private var isShowingHelp = false
    @State private var isForgettingPairing = false
    @State private var connectionTaskID: UUID?
    @State private var connectionTask: Task<Void, Never>?
    @State private var repairTaskID: UUID?
    @State private var recoveryTask: Task<Void, Never>?
    @State private var repairTask: Task<Void, Never>?
    @State private var pairingCode = ""
    @State private var isSubmittingPairingCode = false
    @State private var hasSubmittedPairingCode = false
    @State private var pairingCodeSubmissionID: UUID?
    @State private var pairingCodeTask: Task<Void, Never>?
    let session: RemoteSessionStore
    let initialAddress: String
    let initialReportedDeviceID: String?
    let initialTarget: TVConnectionTarget?

    init(
        session: RemoteSessionStore,
        initialAddress: String = "",
        initialReportedDeviceID: String? = nil,
        initialTarget: TVConnectionTarget? = nil,
        discovery: TVDiscoveryStore = TVDiscoveryStore(),
        networkMonitor: LocalNetworkMonitor = .applicationMonitor()
    ) {
        self.session = session
        let permittedInitialTarget = initialTarget.flatMap {
            TVDistributionPolicy.current.permits($0.brand) ? $0 : nil
        }
        let discardsInitialTarget = initialTarget != nil && permittedInitialTarget == nil
        self.initialTarget = permittedInitialTarget
        self.initialAddress =
            discardsInitialTarget ? "" : (permittedInitialTarget?.address.rawValue ?? initialAddress)
        self.initialReportedDeviceID =
            discardsInitialTarget
            ? nil
            : (permittedInitialTarget?.expectedSavedDeviceID ?? permittedInitialTarget?.reportedDeviceID
                ?? initialReportedDeviceID)
        _address = State(initialValue: self.initialAddress)
        _selectedBrand = State(initialValue: permittedInitialTarget?.brand)
        _manualBrand = State(initialValue: permittedInitialTarget?.brand ?? .samsung)
        _usesLegacyVizioConnection = State(initialValue: permittedInitialTarget?.controlPort == 9000)
        _selectedTarget = State(initialValue: permittedInitialTarget)
        _discovery = State(initialValue: discovery)
        _networkMonitor = State(initialValue: networkMonitor)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text(TVBuildFlavor.compiled.supportDescription)
                        .font(.footnote)
                        .foregroundStyle(HafaTheme.secondaryText)
                        .accessibilityIdentifier("tvBuildSupportDescription")
                }
                if networkMonitor.isReachable == false {
                    wifiRecoverySection
                } else if !(hasAttemptedSetupConnection && isBusy) {
                    discoverySection
                    if showsSearchDetails {
                        searchDetailsSection
                    }
                }
                connectionStatusSection
                if !requiresSavedTVManagement { manualSetupSection }
            }
            .scrollContentBackground(.hidden)
            .background(HafaTheme.canvas)
            .tint(HafaTheme.accent)
            .navigationTitle("Add TV")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Help", systemImage: "questionmark.circle") {
                        isShowingHelp = true
                    }
                    .frame(minWidth: 44, minHeight: 44)
                    .accessibilityIdentifier("setupHelpButton")
                }
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        dismiss()
                    }
                }
            }
            .confirmationDialog(
                "Choose the saved TV", isPresented: $isChoosingSavedTV, titleVisibility: .visible
            ) {
                ForEach(ambiguousSavedTVs) { saved in
                    Button(savedTVChoiceLabel(saved)) {
                        guard let candidate = ambiguousCandidate else { return }
                        beginConnection(
                            to: candidate,
                            target: candidate.connectionTarget.expectingSavedIdentity(saved.reportedDeviceID)
                        )
                        ambiguousCandidate = nil
                        ambiguousSavedTVs = []
                    }
                }
                Button("Cancel", role: .cancel) {
                    ambiguousCandidate = nil
                    ambiguousSavedTVs = []
                }
            } message: {
                Text(
                    "More than one saved TV matches this discovery name. Choose the TV you intend to control. Its saved security identity will still be checked."
                )
            }
            .sheet(isPresented: $isShowingHelp) {
                HafaRemoteHelpView()
            }
            .task {
                isDiscoveryForeground = scenePhase != .background
                applyDiscoveryAction(
                    discoveryLifecycle.appear(
                        wifi: networkMonitor.isReachable, foreground: isDiscoveryForeground,
                        blocked: blocksAutomaticDiscovery))
            }
            .onAppear {
                preparePairingRepairIfNeeded(for: session.state)
            }
            .onDisappear {
                discoveryLifecycle.disappear()
                discovery.stop()
                connectionTaskID = nil
                connectionTask?.cancel()
                connectionTask = nil
                repairTaskID = nil
                recoveryTask?.cancel()
                recoveryTask = nil
                repairTask?.cancel()
                repairTask = nil
                resetPairingCodeSubmission()
                // Leave a saved TV's own recovery running when setup only browsed.
                guard hasAttemptedSetupConnection, !session.canSendCommands else { return }
                Task {
                    await session.disconnect(clearRememberedTV: false)
                }
            }
            .onChange(of: networkMonitor.isReachable) { _, _ in
                updateDiscoveryAvailability()
            }
            .onChange(of: blocksAutomaticDiscovery) { _, _ in
                updateDiscoveryAvailability()
            }
            .onChange(of: scenePhase) { _, phase in
                // System permission dialogs also cause .inactive; they must not restart setup.
                if phase == .background { isDiscoveryForeground = false }
                if phase == .active { isDiscoveryForeground = true }
                updateDiscoveryAvailability()
            }
            .onChange(of: discovery.isSearching) { _, searching in
                if !searching {
                    session.diagnostics.finishDiscovery(collection: &discoveryCollection)
                }
            }
            .onChange(of: discovery.state) { _, state in
                if let announcement = discoveryAnnouncement(for: state) {
                    UIAccessibility.post(notification: .announcement, argument: announcement)
                }
            }
            .onChange(of: discovery.televisions.count) { _, count in
                guard count > 0 else { return }
                let announcement = count == 1 ? "Found one TV." : "Found \(count) TVs."
                UIAccessibility.post(notification: .announcement, argument: announcement)
            }
            .onChange(of: session.state) { _, state in
                if case .pairing = state {
                    // Preserve entered digits while the selected TV is waiting.
                } else {
                    resetPairingCodeSubmission()
                    pairingCode = ""
                    hasSubmittedPairingCode = false
                }
                preparePairingRepairIfNeeded(for: state)
                if let announcement = accessibilityAnnouncement(for: state) {
                    UIAccessibility.post(notification: .announcement, argument: announcement)
                }
                if case .connected = state {
                    dismiss()
                }
            }
        }
        .tint(HafaTheme.accent)
    }

    @ViewBuilder
    private var searchDetailsSection: some View {
        Section("Search details") {
            ForEach(TVDistributionPolicy.current.permittedBrands, id: \.self) { brand in
                VStack(alignment: .leading, spacing: 4) {
                    if let brandName = brand.presentedName {
                        Text(brandName).font(.subheadline.weight(.semibold))
                    }
                    Text(discovery.searchDetail(for: brand))
                        .font(.subheadline)
                        .foregroundStyle(HafaTheme.secondaryText)
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("discoveryDetail-\(brand.rawValue)")
            }
        }
    }

    private var showsSearchDetails: Bool {
        discovery.hasSearchIssues
            || (discovery.state == .noResults
                && discovery.progress.contains { $0.stage == .advertised })
            || (discovery.state == .results && !discovery.isSearching
                && TVDistributionPolicy.current.permittedBrands.contains { brand in
                    !discovery.televisions.contains { $0.brand == brand }
                })
    }

    private var wifiRecoverySection: some View {
        Section {
            Label("Connect to home Wi-Fi", systemImage: "wifi.exclamationmark")
                .font(.headline)
            Text(
                "A Wi-Fi connection is unavailable. Connect this iPhone to the same home network as your TV. Your TV can use Wi-Fi or Ethernet. Hafa Remote will search again automatically."
            )
            .foregroundStyle(HafaTheme.secondaryText)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("setupWiFiRecovery")
    }

    @ViewBuilder
    private var discoverySection: some View {
        switch discovery.state {
        case .idle, .searching:
            Section {
                VStack(spacing: 18) {
                    Image(systemName: "tv.badge.wifi")
                        .font(.system(size: 42, weight: .medium))
                        .foregroundStyle(HafaTheme.accent)
                        .accessibilityHidden(true)

                    VStack(spacing: 6) {
                        Text("Looking for TVs…")
                            .font(.headline)
                        Text(
                            "Keep your TV on and on the same home network. This iPhone uses Wi-Fi; your TV can use Wi-Fi or Ethernet."
                        )
                        .font(.subheadline)
                        .foregroundStyle(HafaTheme.secondaryText)
                        .multilineTextAlignment(.center)
                    }

                    ProgressView()
                        .tint(HafaTheme.accent)
                        .accessibilityLabel("Searching for nearby TVs")
                        .accessibilityIdentifier("tvDiscoveryProgress")
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 18)
            }

        case .results:
            Section {
                ForEach(discovery.televisions) { television in
                    Button {
                        connect(to: television)
                    } label: {
                        HStack(spacing: 14) {
                            Image(systemName: "tv")
                                .font(.title3.weight(.medium))
                                .foregroundStyle(HafaTheme.accent)
                                .frame(width: 42, height: 42)
                                .background(
                                    HafaTheme.accent.opacity(0.12),
                                    in: RoundedRectangle(cornerRadius: 12)
                                )
                                .accessibilityHidden(true)

                            VStack(alignment: .leading, spacing: 3) {
                                Text(television.brand.presentedDeviceText(television.displayName))
                                    .font(.body.weight(.semibold))
                                    .foregroundStyle(.primary)
                                Text(television.brand.detail(model: television.modelName))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }

                            Spacer(minLength: 8)

                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.tertiary)
                                .accessibilityHidden(true)
                        }
                        .frame(minHeight: 56)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(isBusy)
                    .accessibilityLabel(
                        [
                            television.brand.presentedDeviceText(television.displayName),
                            television.brand.presentedName,
                            television.brand.presentedDeviceText(television.modelName),
                        ]
                        .compactMap { $0 }
                        .joined(separator: ", ")
                    )
                    .accessibilityHint("Connects Hafa Remote to this TV")
                    .accessibilityIdentifier("discoveredTVButton")
                }
                if discovery.isSearching {
                    ProgressView("Looking for more TVs…")
                        .frame(minHeight: 44)
                        .accessibilityIdentifier("additionalTVSearchProgress")
                } else {
                    Button("Scan Again", systemImage: "arrow.clockwise") { startDiscovery() }
                        .frame(minHeight: 44)
                        .disabled(isBusy)
                        .accessibilityIdentifier("scanAgainButton")
                }
            } header: {
                Text("Nearby TVs")
            } footer: {
                Text("Tap your TV, then follow the pairing instructions.")
            }

        case .noResults:
            Section {
                VStack(alignment: .leading, spacing: 14) {
                    Label("No TVs ready to pair", systemImage: "tv.slash")
                        .font(.headline)

                    Text(
                        showsSearchDetails
                            ? "Check the search details below. Keep the TV on and on the same home network, without guest Wi-Fi isolation."
                            : "No TVs were found in this search. Keep the TV on and on the same home network, without guest Wi-Fi isolation."
                    )
                    .font(.subheadline)
                    .foregroundStyle(HafaTheme.secondaryText)

                    Button("Scan Again", systemImage: "arrow.clockwise") {
                        startDiscovery()
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(HafaTheme.accent)
                    .foregroundStyle(HafaTheme.onAccent)
                    .accessibilityIdentifier("scanAgainButton")
                }
                .padding(.vertical, 8)
            }

        case .permissionDenied:
            Section {
                VStack(alignment: .leading, spacing: 14) {
                    Label("Local Network access is off", systemImage: "wifi.exclamationmark")
                        .font(.headline)

                    Text(
                        "Allow Local Network access so Hafa Remote can find TVs in your home. Nothing is sent to Shimizu Technology."
                    )
                    .font(.subheadline)
                    .foregroundStyle(HafaTheme.secondaryText)

                    Button("Open iPhone Settings", systemImage: "gear") {
                        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
                        openURL(url)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(HafaTheme.accent)
                    .foregroundStyle(HafaTheme.onAccent)
                }
                .padding(.vertical, 8)
            }

        case .failed:
            Section {
                VStack(alignment: .leading, spacing: 14) {
                    Label("TV search stopped", systemImage: "exclamationmark.triangle")
                        .font(.headline)
                    Text(
                        "Hafa Remote could not search this Wi-Fi network. Try again or use the troubleshooting option below."
                    )
                    .font(.subheadline)
                    .foregroundStyle(HafaTheme.secondaryText)
                    Button("Try Again", systemImage: "arrow.clockwise") {
                        startDiscovery()
                    }
                    .accessibilityIdentifier("scanAgainButton")
                }
                .padding(.vertical, 8)
            }
        }
    }

    @ViewBuilder
    private var connectionStatusSection: some View {
        switch session.state {
        case .idle:
            EmptyView()
        case .connecting:
            Section {
                Label(
                    "Connecting to \(selectedTV.map { $0.brand.presentedDeviceText($0.displayName) } ?? "TV")…",
                    systemImage: "wifi")
            }
        case .pairing:
            Section {
                if let brand = selectedBrand, brand == .sony || brand == .vizio {
                    pairingCodeEntry(for: brand)
                } else {
                    Label(
                        "Choose Allow if your TV asks to approve Hafa Remote.",
                        systemImage: "tv.badge.wifi"
                    )
                }
            }
        case .connected:
            EmptyView()
        case .reconnecting(let attempt):
            Section {
                Label("Reconnecting to the TV (attempt \(attempt))…", systemImage: "arrow.clockwise")
            }
        case .offline:
            connectionErrorSection(
                "The TV did not respond. Make sure it is on and connected to the same home network.")
        case .denied:
            connectionErrorSection(pairingDeniedMessage)
        case .savedPairingRejected:
            connectionErrorSection(
                "The TV no longer accepts its saved pairing. Remove it and approve Hafa Remote again.")
        case .certificateChanged:
            connectionErrorSection(
                "The TV's security identity changed. Remove the saved pairing before reconnecting.")
        case .unsupported:
            connectionErrorSection("This TV does not support the secure pairing required by Hafa Remote.")
        case .failed(let failure):
            connectionErrorSection(failure.message)
        }
    }

    private var manualSetupSection: some View {
        Section {
            Button {
                if accessibilityReduceMotion {
                    isShowingManualSetup.toggle()
                } else {
                    withAnimation {
                        isShowingManualSetup.toggle()
                    }
                }
            } label: {
                HStack {
                    Label("TV not showing up?", systemImage: "network")
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(isShowingManualSetup ? 90 : 0))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("manualSetupButton")
            .accessibilityValue(isShowingManualSetup ? "Expanded" : "Collapsed")

            if isShowingManualSetup {
                // Keep controls as separate Form rows. A stacked menu Picker can otherwise
                // claim the hit area of neighboring text fields and repair actions.
                Group {
                    Text(
                        TVBuildFlavor.compiled == .samsungPublic
                            ? "Enter your TV's private address from its network settings. Choose Allow when the TV asks to approve Hafa Remote."
                            : "Choose the TV brand, then enter its private address from the TV network settings. Samsung asks for approval, Sony shows a pairing code, and Vizio shows a PIN."
                    )
                    .font(.footnote)
                    .foregroundStyle(HafaTheme.secondaryText)

                    if TVDistributionPolicy.current.permittedBrands.count > 1 {
                        Picker("TV Brand", selection: $manualBrand) {
                            ForEach(TVDistributionPolicy.current.permittedBrands, id: \.self) { brand in
                                Text(brand.displayName).tag(brand)
                            }
                        }
                        .disabled(isBusy)
                        .frame(minHeight: 44)
                        .accessibilityIdentifier("manualTVBrandPicker")
                    }
                    #if !HAFA_PUBLIC_BUILD
                        if manualBrand == .vizio {
                            Toggle("Try older Vizio connection", isOn: $usesLegacyVizioConnection)
                                .disabled(isBusy)
                                .frame(minHeight: 44)
                                .accessibilityIdentifier("manualVizioLegacyConnection")
                            Text(
                                "Try this if the normal Vizio connection fails. It only changes how this TV address is contacted."
                            )
                            .font(.footnote)
                            .foregroundStyle(HafaTheme.secondaryText)
                        }
                    #endif
                    if let manualFailure { Text(manualFailure).foregroundStyle(.secondary) }
                    TextField("192.168.1.25", text: $address)
                        .keyboardType(.numbersAndPunctuation)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .disabled(isBusy)
                        .frame(minHeight: 44)
                        .accessibilityLabel("TV IP address")
                        .accessibilityIdentifier("tvIPAddressField")

                    Button {
                        connectManually()
                    } label: {
                        HStack {
                            Text(
                                isForgettingPairing
                                    ? "Removing saved pairing…"
                                    : isBusy ? "Connecting…" : "Connect with TV Address"
                            )
                            Spacer()
                            if isBusy {
                                ProgressView()
                            }
                        }
                        .frame(minHeight: 44)
                    }
                    .disabled(
                        isBusy || networkMonitor.isReachable == false
                            || address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    )
                    .accessibilityIdentifier("connectToTVButton")

                    if canForgetPairing {
                        Button("Forget Saved Pairing and Retry", role: .destructive) {
                            let operationID = UUID()
                            let requestedAddress = address
                            repairTaskID = nil
                            repairTask?.cancel()
                            repairTaskID = operationID
                            repairTask = Task {
                                await forgetAndRetry(for: requestedAddress)
                                guard repairTaskID == operationID else { return }
                                repairTaskID = nil
                                repairTask = nil
                            }
                        }
                        .disabled(isForgettingPairing)
                        .frame(minHeight: 44)
                        .accessibilityIdentifier("forgetPairingButton")
                    }
                }
            }
        }
    }

    private var pairingDeniedMessage: String {
        switch selectedBrand {
        case .sony:
            "The Sony pairing code was not accepted. Find the TV and try again."
        case .vizio:
            "The Vizio PIN was not accepted. Find the TV and try again."
        case .samsung, .none:
            "The TV did not approve Hafa Remote. Try again and choose Allow on the TV."
        }
    }

    private var isBusy: Bool {
        switch session.state {
        case .connecting, .pairing, .reconnecting:
            true
        default:
            isForgettingPairing
        }
    }

    private var requiresSavedTVManagement: Bool {
        SavedTVPairingRecovery.requiresManagement(
            state: session.state, target: selectedTarget ?? initialTarget,
            failedSamsungTarget: session.failedSamsungPairingTarget, savedTVs: savedTVs
        )
    }

    private var canForgetPairing: Bool {
        guard !requiresSavedTVManagement else { return false }
        let endpoint = address.trimmingCharacters(in: .whitespacesAndNewlines)
        if (selectedBrand ?? .samsung) == .samsung {
            return session.failedSamsungPairingTarget?.address.rawValue == endpoint
        }
        return switch session.state {
        case .savedPairingRejected, .certificateChanged, .failed(.timedOut(.forgetPairing)):
            !endpoint.isEmpty
        default:
            false
        }
    }

    private func preparePairingRepairIfNeeded(for state: RemoteSessionState) {
        switch state {
        case .savedPairingRejected, .certificateChanged:
            guard !requiresSavedTVManagement else { return }
            if address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                address = session.lastConnectedTV?.address.rawValue ?? ""
            }
            if !address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                isShowingManualSetup = true
            }
        default:
            return
        }
    }

    private func startDiscovery() {
        applyDiscoveryAction(
            discoveryLifecycle.requestSearch(
                wifi: networkMonitor.isReachable, foreground: isDiscoveryForeground,
                blocked: blocksAutomaticDiscovery))
    }

    private var blocksAutomaticDiscovery: Bool {
        isBusy || connectionTaskID != nil || repairTaskID != nil || recoveryTask != nil
            || isChoosingSavedTV || (hasAttemptedSetupConnection && session.canSendCommands)
    }

    private func updateDiscoveryAvailability() {
        applyDiscoveryAction(
            discoveryLifecycle.update(
                wifi: networkMonitor.isReachable, foreground: isDiscoveryForeground,
                blocked: blocksAutomaticDiscovery))
    }

    private func applyDiscoveryAction(_ action: TVSetupDiscoveryLifecycle.Action) {
        switch action {
        case .none: return
        case .stop:
            discovery.stop()
            session.diagnostics.finishDiscovery(collection: &discoveryCollection)
            return
        case .start: break
        }
        discoveryCollection = session.diagnostics.captureCollection()
        session.diagnostics.record(.discoveryStarted, collection: discoveryCollection)
        let collection = discoveryCollection
        discovery.start { [session] progress in
            session.diagnostics.recordDiscovery(progress, collection: collection)
        }
    }

    private func connect(to television: DiscoveredTV) {
        switch SavedTVDiscoveryAssociation.resolve(television, savedTVs: savedTVs) {
        case .newCandidate(let target), .saved(let target):
            beginConnection(to: television, target: target)
        case .requiresChoice(let matches):
            ambiguousCandidate = television
            ambiguousSavedTVs = matches
            isChoosingSavedTV = true
        }
    }

    private func savedTVChoiceLabel(_ saved: SavedTV) -> String {
        [saved.displayName, saved.roomName, saved.brand.presentedDeviceText(saved.modelName)].compactMap {
            $0
        }.joined(separator: " • ")
    }

    private func beginConnection(to television: DiscoveredTV, target: TVConnectionTarget) {
        discoveryLifecycle.selectTV()
        resetPairingCodeSubmission()
        selectedTV = television
        selectedBrand = television.brand
        manualBrand = television.brand
        usesLegacyVizioConnection = television.controlPort == 9000
        selectedTarget = target
        pairingCode = ""
        hasSubmittedPairingCode = false
        address = television.address.rawValue
        discovery.stop()
        connect(to: target)
    }

    private func connectManually() {
        discoveryLifecycle.selectTV()
        resetPairingCodeSubmission()
        selectedTV = nil
        selectedBrand = manualBrand
        pairingCode = ""
        hasSubmittedPairingCode = false
        discovery.stop()
        connectUsingCurrentAddress()
    }

    private func connect(to target: TVConnectionTarget) {
        // Only a connection setup actually starts may be torn down when setup closes.
        hasAttemptedSetupConnection = true
        let operationID = UUID()
        connectionTaskID = nil
        connectionTask?.cancel()
        connectionTaskID = operationID
        connectionTask = Task {
            await session.connect(to: target)
            guard connectionTaskID == operationID else { return }
            connectionTaskID = nil
            connectionTask = nil
        }
    }

    private func connectUsingCurrentAddress() {
        do {
            let validated = try PrivateIPv4Address(address.trimmingCharacters(in: .whitespacesAndNewlines))
            let target = ManualTVTargetFactory.target(
                address: validated, brand: manualBrand, savedTarget: selectedTarget ?? initialTarget,
                vizioPort: manualBrand == .vizio ? (usesLegacyVizioConnection ? 9000 : 7345) : nil)
            selectedBrand = manualBrand
            selectedTarget = target
            manualFailure = nil
            connect(to: target)
        } catch {
            manualFailure =
                (error as? PrivateIPv4AddressError)?.errorDescription
                ?? "Enter the TV's private network address."
        }
    }

    private func connectionErrorSection(_ message: String) -> some View {
        Section {
            VStack(alignment: .leading, spacing: 12) {
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(HafaTheme.warning)
                    .accessibilityIdentifier("setupErrorMessage")

                if requiresSavedTVManagement {
                    Text(
                        "Close setup, open My TVs, and forget only this TV. Then choose Add TV to approve it again."
                    )
                    .accessibilityIdentifier("savedTVManagementRecoveryMessage")
                    Button("Close Setup") { dismiss() }
                        .frame(minHeight: 44)
                        .accessibilityIdentifier("closeSetupForSavedTVManagement")
                }

                Button("Find TVs Again", systemImage: "arrow.clockwise") {
                    connectionTask?.cancel()
                    recoveryTask?.cancel()
                    recoveryTask = Task {
                        await session.disconnect(clearRememberedTV: false)
                        guard !Task.isCancelled else { return }
                        hasAttemptedSetupConnection = false
                        recoveryTask = nil
                        startDiscovery()
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func pairingCodeEntry(for brand: TVBrand) -> some View {
        let isSony = brand == .sony
        let requiredLength = isSony ? 6 : 4
        let fieldIdentifier = isSony ? "sonyPairingCodeField" : "vizioPairingCodeField"
        let buttonIdentifier =
            isSony ? "submitSonyPairingCodeButton" : "submitVizioPairingCodeButton"

        VStack(alignment: .leading, spacing: 14) {
            Label(
                isSony
                    ? "Enter the code shown on your Sony TV."
                    : "Enter the PIN shown on your Vizio TV.",
                systemImage: "number"
            )
            .font(.headline)

            TextField(isSony ? "6-character code" : "4-digit PIN", text: $pairingCode)
                .keyboardType(isSony ? .asciiCapable : .numberPad)
                .textInputAutocapitalization(isSony ? .characters : .never)
                .autocorrectionDisabled()
                .textContentType(.oneTimeCode)
                .onChange(of: pairingCode) { _, value in
                    pairingCode = sanitizedPairingCode(value, for: brand)
                }
                .accessibilityLabel("\(brand.displayName) TV pairing code")
                .accessibilityIdentifier(fieldIdentifier)

            Button {
                submitPairingCode(requiredLength: requiredLength)
            } label: {
                HStack {
                    Text(
                        hasSubmittedPairingCode
                            ? "Code Submitted" : "Pair \(brand.displayName) TV"
                    )
                    Spacer()
                    if isSubmittingPairingCode {
                        ProgressView()
                    }
                }
            }
            .disabled(
                pairingCode.count != requiredLength || isSubmittingPairingCode
                    || hasSubmittedPairingCode
            )
            .accessibilityIdentifier(buttonIdentifier)
        }
    }

    private func sanitizedPairingCode(_ value: String, for brand: TVBrand) -> String {
        switch brand {
        case .sony:
            String(value.uppercased().filter(\.isHexDigit).prefix(6))
        case .vizio:
            String(value.filter(\.isNumber).prefix(4))
        case .samsung:
            ""
        }
    }

    private func submitPairingCode(requiredLength: Int) {
        guard pairingCode.count == requiredLength,
            !isSubmittingPairingCode,
            !hasSubmittedPairingCode
        else {
            return
        }
        pairingCodeTask?.cancel()
        isSubmittingPairingCode = true
        let submittedCode = pairingCode
        let operationID = UUID()
        pairingCodeSubmissionID = operationID
        pairingCodeTask = Task {
            defer {
                if pairingCodeSubmissionID == operationID {
                    pairingCodeSubmissionID = nil
                    isSubmittingPairingCode = false
                    pairingCodeTask = nil
                }
            }
            do {
                try await session.submitPairingCode(submittedCode)
                guard !Task.isCancelled, pairingCodeSubmissionID == operationID else { return }
                hasSubmittedPairingCode = true
            } catch is CancellationError {
                return
            } catch {
                guard pairingCodeSubmissionID == operationID else { return }
                UIAccessibility.post(
                    notification: .announcement,
                    argument: "The pairing code could not be submitted. Try again."
                )
            }
        }
    }

    private func resetPairingCodeSubmission() {
        pairingCodeSubmissionID = nil
        pairingCodeTask?.cancel()
        pairingCodeTask = nil
        isSubmittingPairingCode = false
    }

    private func forgetAndRetry(for address: String) async {
        guard !isForgettingPairing else { return }
        isForgettingPairing = true
        defer { isForgettingPairing = false }
        hasAttemptedSetupConnection = true
        let repairBrand = selectedBrand ?? selectedTarget?.brand ?? initialTarget?.brand ?? .samsung
        let endpointAddress = address.trimmingCharacters(in: .whitespacesAndNewlines)
        let repairTarget = [selectedTarget, initialTarget]
            .compactMap { $0 }
            .first(where: { $0.brand == repairBrand && $0.address.rawValue == endpointAddress })
        selectedBrand = repairBrand
        do {
            if repairBrand == .samsung {
                try await session.forgetAndRetryFailedSamsungPairing(for: endpointAddress)
                return
            }
            try await session.forgetPairing(
                for: address,
                reportedDeviceID:
                    repairTarget?.expectedSavedDeviceID ?? repairTarget?.reportedDeviceID
                    ?? (address == initialAddress ? initialReportedDeviceID : nil),
                brand: repairBrand
            )
            try Task.checkCancellation()
            if let repairTarget {
                await session.connect(to: repairTarget)
            } else {
                let endpoint = try PrivateIPv4Address(address.trimmingCharacters(in: .whitespacesAndNewlines))
                let target = ManualTVTargetFactory.target(address: endpoint, brand: repairBrand)
                await session.connect(to: target)
            }
        } catch is CancellationError {
            return
        } catch {
            UIAccessibility.post(
                notification: .announcement,
                argument: "The saved pairing could not be removed. Find the TV again and retry."
            )
        }
    }

    private func discoveryAnnouncement(for state: TVDiscoveryState) -> String? {
        switch state {
        case .noResults:
            return "No supported TVs were found."
        case .permissionDenied:
            return "Local Network access is off."
        case .failed:
            return "TV search stopped."
        case .idle, .searching, .results:
            return nil
        }
    }

    private func accessibilityAnnouncement(for state: RemoteSessionState) -> String? {
        switch state {
        case .pairing:
            switch selectedBrand {
            case .sony:
                "Enter the six-character code shown on your Sony TV."
            case .vizio:
                "Enter the four-digit PIN shown on your Vizio TV."
            case .samsung, .none:
                "Choose Allow if your TV asks to approve Hafa Remote."
            }
        case .connected(let tv):
            "Connected to \(tv.brand.presentedDeviceText(tv.modelName))."
        case .denied:
            pairingDeniedMessage
        case .savedPairingRejected:
            "The TV no longer accepts its saved pairing. Remove it before reconnecting."
        case .certificateChanged:
            "The TV's security identity changed. Remove the saved pairing before reconnecting."
        case .unsupported:
            "This TV is not supported."
        case .offline:
            "The TV is unavailable."
        case .failed(let failure):
            failure.message
        case .idle, .connecting, .reconnecting:
            nil
        }
    }
}

enum SavedTVPairingRecovery {
    /// A saved TV's pairing is removed only from My TVs, where the user sees which TV it is.
    /// That covers a remembered target, and also a manual attempt whose endpoint reported the ID
    /// of a TV already in the library: setup never offers an inline forget for it.
    static func requiresManagement(
        state: RemoteSessionState, target: TVConnectionTarget?,
        failedSamsungTarget: TVConnectionTarget? = nil, savedTVs: [SavedTV] = []
    ) -> Bool {
        switch state {
        case .savedPairingRejected, .certificateChanged: break
        default: return false
        }
        if target?.expectedSavedDeviceID != nil { return true }
        guard let failedID = failedSamsungTarget?.expectedDiscoveredDeviceID else { return false }
        return savedTVs.contains {
            $0.brand == .samsung && $0.reportedDeviceID == failedID && !$0.pendingCredentialRemoval
        }
    }
}

/// Discovery metadata may locate a saved TV, but never becomes its security identity.
@MainActor
enum SavedTVDiscoveryAssociation {
    case newCandidate(TVConnectionTarget)
    case saved(TVConnectionTarget)
    case requiresChoice([SavedTV])

    static func resolve(_ candidate: DiscoveredTV, savedTVs: [SavedTV]) -> Self {
        let matches = savedTVs.filter { saved in
            guard saved.brand == candidate.brand, !saved.pendingCredentialRemoval else { return false }
            let aliasMatches = candidate.discoveryIdentifier.map { saved.discoveryIdentifier == $0 } ?? false
            // Sony's advertisement hash has the shape of a certificate fingerprint;
            // only an alias persisted after authentication may associate those records.
            let stableIDMatches =
                candidate.brand != .sony
                && saved.reportedDeviceID == (candidate.verifiedDeviceID ?? candidate.reportedIdentifier)
            return aliasMatches || stableIDMatches
        }
        guard let saved = matches.first else { return .newCandidate(candidate.connectionTarget) }
        guard matches.count == 1 else { return .requiresChoice(matches) }
        return .saved(candidate.connectionTarget.expectingSavedIdentity(saved.reportedDeviceID))
    }
}

#Preview {
    TVSetupView(session: RemoteSessionStore())
        .modelContainer(for: SavedTV.self, inMemory: true)
}
