import SwiftUI
import UIKit

struct RemoteControlView: View {
    @Environment(\.openURL) private var openURL
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.scenePhase) private var scenePhase

    let tvName: String
    let modelName: String
    let statusLabel: String
    let isConnected: Bool
    var powerState: TVPowerState = .unknown
    let isReconnecting: Bool
    let isAwaitingApproval: Bool
    var recoveryActions: Set<TVRecoveryAction> = [.retryConnection, .findTV, .openSettings]
    let capabilities: Set<TVCapability>
    let canPowerOnTV: Bool
    let powerOnWasVerified: Bool
    let powerOnHelpText: String
    let powerOnFailureText: String
    let powerOffFailureText: String
    var convenienceContext: RemoteConvenienceContext? = nil
    var showTVs: (@MainActor () -> Void)? = nil
    /// The offline demo reuses this remote; it shows its simulated screen above the controls,
    /// takes its own title, and never words a result as reaching a TV.
    var demoScreen: AnyView? = nil
    var navigationTitle = "Remote"
    /// A new connection discards the previous controls' physical press owners.
    var inputConnectionID: UUID? = nil
    /// The live session admits physical input before SwiftUI can start independent tasks.
    var submitCommand: RemoteControlInput? = nil
    let action: @MainActor @Sendable (RemoteCommand) async -> Void
    let textAction: @MainActor @Sendable (RemoteTextInput) async throws -> Void
    let powerOnAction: @MainActor @Sendable () async throws -> Void
    let powerOffAction: @MainActor @Sendable () async throws -> Void
    let retry: @MainActor @Sendable () async -> Void
    let showTVSetup: @MainActor @Sendable () -> Void

    @AppStorage("remoteUsesSwipeNavigation") private var savedUsesSwipeNavigation = false
    /// The demo starts from the saved choice but never changes it for the real remote.
    @State private var demoUsesSwipeNavigation: Bool?
    @State private var isConfirmingPowerOff = false
    @State private var isShowingKeyboard = false
    @State private var isPoweringOnTV = false
    @State private var isPoweringOffTV = false
    @State private var activePowerOnID: UUID?
    @State private var activePowerOffID: UUID?
    @State private var powerOnTask: Task<Void, Never>?
    @State private var powerOffTask: Task<Void, Never>?
    @State private var powerFailure: PowerFailure?
    /// True once the remote has been without a connection for the whole quiet window. It is a
    /// single clock, restarted only by a connection, by returning from the background, and by
    /// the view first appearing, so routine reconnects never move the controls and a user's own
    /// retry or wake keeps the recovery card in place.
    @State private var showsRecovery = false
    @State private var recoveryTimer: Task<Void, Never>?
    @State private var wasInBackground = false
    /// False while More Controls covers the remote, so a hidden remote neither starts a recovery
    /// window nor speaks over the screen in front of it.
    @State private var isVisible = false
    /// Whether the wake row showed while the TV was last connected. A quiet reconnect keeps that
    /// presentation, so a TV that reported power on does not gain a row when the report clears.
    @State private var connectedShowedWakeRow: Bool?
    @State private var isShowingMoreControls = false

    /// How long a routine reconnect stays a quiet header status before recovery actions appear.
    static let quietReconnectWindow: Duration = .seconds(3)

    /// Builds the adaptive connected or recovery remote surface.
    var body: some View {
        ZStack {
            HafaTheme.canvas
                .ignoresSafeArea()

            // The remote is one fixed surface whenever it fits; scrolling is only a fallback
            // for large text sizes and small screens with a recovery card showing.
            ViewThatFits(in: .vertical) {
                ForEach(Self.padSizes(isAccessibilitySize: dynamicTypeSize.isAccessibilitySize), id: \.self) {
                    remoteSurface(padSize: $0)
                        .frame(maxHeight: .infinity)
                }
                ScrollView {
                    remoteSurface(padSize: dynamicTypeSize.isAccessibilitySize ? 360 : 330)
                }
                .scrollBounceBehavior(.basedOnSize)
            }
        }
        .tint(HafaTheme.accent)
        .navigationTitle(navigationTitle)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) { tvSwitcher }
            ToolbarItem(placement: .topBarTrailing) { powerButton }
        }
        .onAppear {
            isVisible = true
            if !isConnected, !showsRecovery { startRecoveryTimer() }
        }
        .onDisappear {
            isVisible = false
            recoveryTimer?.cancel()
            recoveryTimer = nil
        }
        .onChange(of: isConnected ? showsWakeRowWhileConnected : nil, initial: true) { _, showed in
            if let showed { connectedShowedWakeRow = showed }
        }
        .onChange(of: isShowingRecoveryCard) { _, isShowing in
            // The one announcement, made when the recovery controls are actually on screen.
            guard isShowing, isVisible else { return }
            UIAccessibility.post(
                notification: .announcement,
                argument: "The TV is not connected. Recovery controls are now available."
            )
        }
        .onChange(of: scenePhase) { _, phase in
            // Backgrounding closes the session; returning gets a fresh quiet window. A brief
            // inactive phase (Control Center, a banner) changes nothing.
            if phase == .background {
                wasInBackground = true
            } else if phase == .active, wasInBackground {
                wasInBackground = false
                restartRecoveryWindow()
            }
        }
        .navigationDestination(isPresented: $isShowingMoreControls) {
            if let convenienceContext {
                RemoteConveniencesView(
                    context: convenienceContext, capabilities: capabilities,
                    isConnected: canControlTV, send: action
                )
                .id(convenienceContext.stableDeviceKey)
            }
        }
        .onChange(of: isConnected) { _, isConnected in
            if isConnected, !isPoweringOnTV {
                if powerFailure?.operation == .powerOn {
                    powerFailure = nil
                }
            }
            restartRecoveryWindow()
        }
        .onChange(of: isPoweringOnTV) { _, isPoweringOnTV in
            guard isPoweringOnTV else { return }
            UIAccessibility.post(notification: .announcement, argument: recoveryMessage)
        }
        .alert(
            "Turn off \(tvName)?",
            isPresented: $isConfirmingPowerOff
        ) {
            Button("Turn Off", role: .destructive) {
                powerOffTV()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            if canPowerOnTV {
                Text(powerOnHelpText)
            } else {
                Text("Reconnect once while the TV is on before Hafa Remote can prepare power on.")
            }
        }
        .alert(item: $powerFailure) { failure in
            Alert(
                title: Text(failure.title),
                message: Text(failure.message),
                dismissButton: .cancel(Text("OK"))
            )
        }
        .sheet(isPresented: $isShowingKeyboard) {
            SamsungTextInputSheet(
                tvName: tvName,
                isConnected: canControlTV,
                isDemo: demoScreen != nil,
                send: textAction
            )
        }
        .onDisappear {
            activePowerOnID = nil
            activePowerOffID = nil
            isPoweringOnTV = false
            isPoweringOffTV = false
            let powerOnTask = powerOnTask
            let powerOffTask = powerOffTask
            self.powerOnTask = nil
            self.powerOffTask = nil
            powerOnTask?.cancel()
            powerOffTask?.cancel()
        }
    }

    /// Pad diameters tried from largest to smallest before the remote falls back to scrolling,
    /// so smaller iPhones keep every control on one screen.
    static func padSizes(isAccessibilitySize: Bool) -> [CGFloat] {
        isAccessibilitySize ? [360] : [330, 290, 250, 220]
    }

    /// Navigation leads, the everyday buttons sit under it, and volume stays nearest the thumb.
    private func remoteSurface(padSize: CGFloat) -> some View {
        VStack(spacing: dynamicTypeSize.isAccessibilitySize ? 24 : 20) {
            demoScreen
            statusBanner
            if capabilities.contains(.navigation) {
                // Spare height centers the pad and keeps the button rows near the thumb.
                navigationArea(padSize: padSize)
                    .frame(maxHeight: .infinity)
                utilityControls
            }
            if capabilities.contains(.playback) {
                playbackControls
            }
            if capabilities.contains(.volume) || capabilities.contains(.mute) {
                volumeControls
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, dynamicTypeSize.isAccessibilitySize ? 20 : 8)
        .padding(.bottom, 16)
        .frame(maxWidth: 440)
        .frame(maxWidth: .infinity)
    }

    /// Shows only the state that needs a decision; a routine reconnect stays in the header.
    @ViewBuilder
    private var statusBanner: some View {
        if isAwaitingApproval {
            recoveryStatus
        } else if isConnected, powerState == .standby {
            standbyStatus
        } else if !isConnected, showsRecovery {
            VStack(spacing: 12) {
                if isReconnecting { recoveryStatus }
                recoveryControls
            }
        } else if isConnected
            ? showsWakeRowWhileConnected
            : !showsRecovery && canOfferPowerOn
                && (connectedShowedWakeRow ?? (powerState == .unknown))
        {
            // Stays through a quiet reconnect so the pad does not move.
            Button {
                powerOnTV()
            } label: {
                Label("Screen dark? Turn On TV", systemImage: "power")
                    .font(.subheadline)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .disabled(isPoweringOnTV || isPoweringOffTV)
            .accessibilityHint("TV power is unknown. Sends an explicit power-on action.")
            .accessibilityIdentifier("remote-explicitPowerOn")
        }
    }

    /// The TV name doubles as the switcher, with its live connection state underneath. The whole
    /// two-line header is the switcher's target; the status stays its own readable element.
    private var tvSwitcher: some View {
        VStack(spacing: 1) {
            HStack(spacing: 4) {
                Text(tvName)
                    .lineLimit(1)
                if showTVs != nil {
                    Image(systemName: "chevron.down")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(HafaTheme.secondaryText)
                }
            }
            .font(.headline)
            .foregroundStyle(HafaTheme.primaryText)
            .accessibilityHidden(showTVs != nil)
            .accessibilityIdentifier("remoteTVName")

            Label {
                Text(powerStatusLabel)
            } icon: {
                Image(systemName: statusSymbol).accessibilityHidden(true)
            }
            // Toolbars show labels as icons only by default; the state must be readable as text.
            .labelStyle(.titleAndIcon)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(isConnected && powerState != .standby ? HafaTheme.accent : HafaTheme.warning)
            .lineLimit(1)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("remoteConnectionStatus")
        }
        .padding(.horizontal, 10)
        .frame(minWidth: 44, minHeight: 44)
        .background {
            if let showTVs {
                Button {
                    showTVs()
                } label: {
                    Color.clear.contentShape(Rectangle())
                }
                .buttonStyle(HeaderSwitcherButtonStyle())
                .accessibilityLabel(tvName)
                .accessibilityHint("Shows saved TVs, rooms, editing, and Add TV")
                .accessibilityIdentifier("myTVsButton")
            }
        }
        .frame(maxWidth: 260)
    }

    private var powerButton: some View {
        Button {
            if offersPowerOff {
                isConfirmingPowerOff = true
            } else {
                powerOnTV()
            }
        } label: {
            Group {
                if isPoweringOnTV || isPoweringOffTV {
                    ProgressView()
                } else {
                    Image(systemName: "power")
                        .font(.body.weight(.semibold))
                }
            }
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
        }
        .foregroundStyle(offersPowerOff ? Color.red : HafaTheme.accent)
        .disabled(
            isPoweringOnTV || isPoweringOffTV || isAwaitingApproval
                || (offersPowerOff && !capabilities.contains(.powerOff))
                || (!offersPowerOff && !canOfferPowerOn)
        )
        .accessibilityLabel(powerAccessibilityLabel)
        .accessibilityHint(powerAccessibilityHint)
        .accessibilityIdentifier(offersPowerOff ? "remote-powerOff" : "remote-powerOn")
    }

    /// The circular pad or the swipe surface, with a corner switch between them.
    private func navigationArea(padSize: CGFloat) -> some View {
        ZStack(alignment: .topTrailing) {
            Group {
                if usesSwipeNavigation {
                    RemoteSwipeControl(isEnabled: canControlTV, action: action, submitCommand: submitCommand)
                        .id(convenienceContext?.stableDeviceKey ?? tvName)
                } else {
                    DirectionPad(isEnabled: canControlTV, action: handleControlInput)
                        .id(inputConnectionID)
                }
            }
            .frame(maxWidth: padSize)
            .frame(maxWidth: .infinity)

            Button {
                usesSwipeNavigation.toggle()
            } label: {
                Image(systemName: usesSwipeNavigation ? "circle.grid.cross" : "hand.draw")
                    .font(.body.weight(.semibold))
                    .remoteSymbolSizeLimit()
                    .foregroundStyle(HafaTheme.secondaryText)
                    .frame(width: 38, height: 38)
                    .background(HafaTheme.surface, in: Circle())
                    .overlay { Circle().strokeBorder(HafaTheme.controlBorder.opacity(0.6), lineWidth: 1) }
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(usesSwipeNavigation ? "Use direction buttons" : "Use swipe pad")
            .accessibilityHint(
                "Switches how you move around the TV screen. Hafa Remote remembers your choice."
            )
            .accessibilityIdentifier("navigationModeToggle")
        }
    }

    private var recoveryControls: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(recoveryMessage)
                .font(.subheadline)
                .foregroundStyle(HafaTheme.secondaryText)

            if canOfferPowerOn {
                Label(
                    powerOnWasVerified
                        ? "Power on worked previously for this TV and network."
                        : powerOnHelpText,
                    systemImage: powerOnWasVerified ? "checkmark.circle" : "info.circle"
                )
                .font(.caption)
                .foregroundStyle(HafaTheme.secondaryText)
                .accessibilityIdentifier("wakeCapabilityMessage")
            }

            if offersPrimaryPowerOn {
                turnOnTVButton
            }

            if recoveryActions.contains(.retryConnection) {
                if offersPrimaryPowerOn {
                    retryButton.buttonStyle(.bordered)
                } else {
                    retryButton
                        .buttonStyle(.borderedProminent)
                        .foregroundStyle(HafaTheme.onAccent)
                }
            }

            HStack {
                if recoveryActions.contains(.findTV) {
                    Button("Find TV", systemImage: "tv.badge.wifi") {
                        showTVSetup()
                    }
                    .frame(minHeight: 46)
                    .accessibilityIdentifier("remoteTVSetupButton")
                }

                Spacer()

                if recoveryActions.contains(.openSettings) {
                    Button("iOS Settings", systemImage: "gear") {
                        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
                        openURL(url)
                    }
                    .frame(minHeight: 46)
                    .accessibilityIdentifier("openIOSSettingsButton")
                }
            }
            .buttonStyle(.bordered)
        }
        .padding(16)
        .background(HafaTheme.surface, in: RoundedRectangle(cornerRadius: 24))
    }

    private var recoveryStatus: some View {
        HStack(alignment: .center, spacing: 14) {
            ProgressView()
                .tint(HafaTheme.accent)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 4) {
                Text(
                    isAwaitingApproval
                        ? "Approve Hafa Remote on your TV" : "Restoring your remote"
                )
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(HafaTheme.primaryText)
                Text(
                    isAwaitingApproval
                        ? "Follow the approval prompt on your TV to finish connecting."
                        : "Trying to reconnect to your saved TV. You can use the recovery actions below."
                )
                .font(.caption)
                .foregroundStyle(HafaTheme.secondaryText)
            }

            Spacer(minLength: 0)
        }
        .padding(16)
        .background(HafaTheme.surface, in: RoundedRectangle(cornerRadius: 24))
        .accessibilityElement(children: .combine)
        .accessibilityLabel(
            isAwaitingApproval
                ? "Approve Hafa Remote on your TV. Follow the approval prompt to finish connecting."
                : "Restoring your remote. Trying to reconnect to your saved TV. Recovery actions are available below."
        )
        .accessibilityIdentifier(
            isAwaitingApproval ? "pairingApprovalStatus" : "automaticReconnectStatus"
        )
    }

    /// Back and Home sit directly under navigation, with typing and extra controls beside them.
    /// The largest text sizes use two rows so captions keep their width.
    @ViewBuilder
    private var utilityControls: some View {
        if dynamicTypeSize.isAccessibilitySize {
            Grid(horizontalSpacing: 12, verticalSpacing: 16) {
                GridRow {
                    backControl
                    homeControl
                }
                if capabilities.contains(.textInput) || convenienceContext != nil {
                    GridRow {
                        if capabilities.contains(.textInput) {
                            captionedControl("Keyboard") { keyboardControl }
                        }
                        if convenienceContext != nil { moreControl }
                    }
                }
            }
        } else {
            HStack(alignment: .top, spacing: 12) {
                backControl
                homeControl
                if capabilities.contains(.textInput) {
                    captionedControl("Keyboard") { keyboardControl }
                }
                if convenienceContext != nil { moreControl }
            }
        }
    }

    private var backControl: some View {
        captionedControl("Back") {
            circleControl(
                .back, image: "arrow.uturn.backward", label: "Back",
                hint: "Returns to the previous TV screen.")
        }
    }

    private var homeControl: some View {
        captionedControl("Home") {
            circleControl(.home, image: "house.fill", label: "Home", hint: "Opens the TV home screen.")
        }
    }

    private var moreControl: some View {
        captionedControl("More") {
            // The destination is attached outside ViewThatFits, so changing the pad size
            // while More Controls is open cannot pop it.
            Button {
                isShowingMoreControls = true
            } label: {
                Image(systemName: "square.grid.2x2")
                    .font(.title3.weight(.semibold))
                    .remoteSymbolSizeLimit()
                    .frame(width: controlSize, height: controlSize)
            }
            .buttonStyle(RemoteControlButtonStyle(shape: .circle))
            .accessibilityLabel("More Controls & Favorites")
            .accessibilityHint("Inputs, channels, and favorite apps for this TV.")
            .accessibilityIdentifier("remoteMoreControls")
        }
    }

    private var playbackControls: some View {
        HStack(spacing: 12) {
            playbackControl(.rewind, image: "backward.fill", label: "Rewind")
            playbackControl(.play, image: "play.fill", label: "Play")
            playbackControl(.pause, image: "pause.fill", label: "Pause")
            playbackControl(.fastForward, image: "forward.fill", label: "Fast forward")
        }
    }

    /// A single rocker for volume, like a physical remote, with Mute beside it.
    private var volumeControls: some View {
        HStack(spacing: 12) {
            if capabilities.contains(.volume) {
                HStack(spacing: 0) {
                    volumeStep(
                        .volumeDown, image: "speaker.minus.fill", label: "Volume down",
                        hint: "Lowers volume. Hold to repeat.")
                    Rectangle()
                        .fill(HafaTheme.controlBorder.opacity(0.45))
                        .frame(width: 1, height: controlSize * 0.5)
                        .accessibilityHidden(true)
                    volumeStep(
                        .volumeUp, image: "speaker.plus.fill", label: "Volume up",
                        hint: "Raises volume. Hold to repeat.")
                }
                .background(HafaTheme.surface, in: Capsule())
                .clipShape(Capsule())
                .overlay { Capsule().strokeBorder(HafaTheme.controlBorder, lineWidth: 1) }
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Volume")
            }
            if capabilities.contains(.mute) {
                circleControl(.mute, image: "speaker.slash.fill", label: "Mute", hint: "Toggles mute.")
            }
        }
    }

    private var keyboardControl: some View {
        Button {
            isShowingKeyboard = true
        } label: {
            Image(systemName: "keyboard")
                .font(.title3.weight(.semibold))
                .remoteSymbolSizeLimit()
                .frame(width: controlSize, height: controlSize)
        }
        .buttonStyle(RemoteControlButtonStyle(shape: .circle))
        .disabled(!canControlTV)
        .accessibilityLabel("Keyboard")
        .accessibilityHint("Opens text entry. Focus a text field on the TV first.")
        .accessibilityIdentifier("remote-keyboard")
    }

    private var controlSize: CGFloat { dynamicTypeSize.isAccessibilitySize ? 72 : 56 }

    private func captionedControl<Content: View>(
        _ caption: String, @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(spacing: 6) {
            content()
            Text(caption)
                .font(.caption2)
                .foregroundStyle(HafaTheme.secondaryText)
                .lineLimit(2)
                .minimumScaleFactor(0.7)
                .multilineTextAlignment(.center)
                .accessibilityHidden(true)
        }
        .frame(maxWidth: .infinity)
    }

    private func circleControl(
        _ command: RemoteCommand, image: String, label: String, hint: String
    ) -> some View {
        RemoteControlButton(
            command: command,
            systemImage: image,
            accessibilityLabel: label,
            accessibilityHint: hint,
            isEnabled: canControlTV,
            size: controlSize,
            shape: .circle,
            action: handleControlInput
        )
    }

    private func playbackControl(_ command: RemoteCommand, image: String, label: String) -> some View {
        RemoteControlButton(
            command: command,
            systemImage: image,
            accessibilityLabel: label,
            accessibilityHint: "Sends \(label.lowercased()) to the active TV app.",
            isEnabled: canControlTV,
            size: dynamicTypeSize.isAccessibilitySize ? 64 : 50,
            shape: .circle,
            action: handleControlInput
        )
        .frame(maxWidth: .infinity)
    }

    private func handleControlInput(_ command: RemoteCommand, hold: RemoteInputLifetime?) {
        if let submitCommand {
            submitCommand(command, hold)
        } else {
            Task { @MainActor in
                guard hold?.isActive != false else { return }
                await action(command)
            }
        }
    }

    private func volumeStep(
        _ command: RemoteCommand, image: String, label: String, hint: String
    ) -> some View {
        RemoteControlButton(
            command: command,
            systemImage: image,
            accessibilityLabel: label,
            accessibilityHint: hint,
            isEnabled: canControlTV,
            size: controlSize,
            repeatsWhileHeld: true,
            shape: .bare,
            fillsWidth: true,
            action: handleControlInput
        )
        .id(inputConnectionID)
    }

    private var isDemo: Bool { demoScreen != nil }

    private var usesSwipeNavigation: Bool {
        get { isDemo ? demoUsesSwipeNavigation ?? savedUsesSwipeNavigation : savedUsesSwipeNavigation }
        nonmutating set {
            if isDemo { demoUsesSwipeNavigation = newValue } else { savedUsesSwipeNavigation = newValue }
        }
    }

    private var recoveryMessage: String {
        if isDemo {
            return isPoweringOnTV ? "Turning the demo screen on." : "The demo screen is off."
        }
        if isPoweringOnTV { return "Connecting to the TV and completing power on." }
        if isReconnecting { return "You can retry now or find your TV." }
        if canPowerOnTV { return "The TV is offline. Turn it on, or retry the connection." }
        return "Controls are paused. Reconnect once while the TV is on to enable power on."
    }

    private var powerAccessibilityHint: String {
        if isDemo {
            return "Turns the demo screen on or off. This changes only the preview on this phone."
        }
        return if offersPowerOff {
            "Asks for confirmation before sending power off. The connection does not prove the screen is awake."
        } else if canPowerOnTV {
            "Sends the saved TV's local power-on action and reconnects when it responds."
        } else {
            "Unavailable until Hafa Remote reconnects while the TV is on."
        }
    }

    /// Keeps the power button's spoken label aligned with its active operation.
    private var powerAccessibilityLabel: String {
        if isPoweringOnTV { return "Turning on TV" }
        if isPoweringOffTV { return "Sending power off" }
        return offersPowerOff ? "Power off TV" : "Turn on TV"
    }

    /// Presents power progress without replacing the session's durable connection state.
    private var powerStatusLabel: String {
        if isPoweringOnTV { return "Turning on TV…" }
        if isPoweringOffTV { return "Sending power off…" }
        if isConnected {
            switch powerState {
            case .standby: return "TV in standby • \(statusLabel)"
            // Many TVs keep the connection open with the screen off, so "Connected" makes no
            // claim about the screen; "Screen dark? Turn On TV" covers that case.
            case .unknown: return statusLabel
            case .on: return statusLabel
            }
        }
        return statusLabel
    }

    private var canControlTV: Bool { isConnected && powerState != .standby }

    /// Hides recovery and, while there is no connection, starts the quiet window again.
    private func restartRecoveryWindow() {
        showsRecovery = false
        recoveryTimer?.cancel()
        recoveryTimer = nil
        if !isConnected { startRecoveryTimer() }
    }

    private func startRecoveryTimer() {
        recoveryTimer?.cancel()
        recoveryTimer = nil
        guard isVisible else { return }
        recoveryTimer = Task { @MainActor in
            try? await Task.sleep(for: Self.quietReconnectWindow)
            guard !Task.isCancelled, !isConnected else { return }
            showsRecovery = true
        }
    }

    private var showsWakeRowWhileConnected: Bool { powerState == .unknown && canOfferPowerOn }

    /// Mirrors the banner's reconnect/offline branch.
    private var isShowingRecoveryCard: Bool {
        !isAwaitingApproval && !isConnected && showsRecovery
    }

    /// Power on is the action most likely to help when the TV is asleep or offline.
    /// `canPowerOnTV` already reflects each brand's wake path, including a saved
    /// wake address. Pairing failures need Find TV instead, so they offer no retry
    /// and no power-on.
    private var canOfferPowerOn: Bool {
        canPowerOnTV && (isConnected || recoveryActions.contains(.retryConnection))
    }

    private var offersPrimaryPowerOn: Bool {
        canOfferPowerOn && !isAwaitingApproval && (!isConnected || powerState == .standby)
    }

    private var statusSymbol: String {
        if isConnected {
            return powerState == .standby ? "moon.zzz.fill" : "checkmark.circle.fill"
        }
        if isReconnecting || isAwaitingApproval { return "arrow.trianglehead.2.clockwise.rotate.90" }
        return "exclamationmark.circle.fill"
    }

    private var turnOnTVButton: some View {
        Button {
            powerOnTV()
        } label: {
            Label(isPoweringOnTV ? "Turning On TV…" : "Turn On TV", systemImage: "power")
                .font(.headline)
                .frame(maxWidth: .infinity)
                .frame(minHeight: 46)
        }
        .buttonStyle(.borderedProminent)
        .tint(HafaTheme.accent)
        .foregroundStyle(HafaTheme.onAccent)
        .disabled(isPoweringOnTV || isPoweringOffTV)
        .accessibilityHint(powerAccessibilityHint)
        .accessibilityIdentifier("recoveryTurnOnTVButton")
    }

    private var retryButton: some View {
        Button {
            Task { @MainActor in
                await retry()
            }
        } label: {
            Label("Retry Connection", systemImage: "arrow.clockwise")
                .font(.headline)
                .frame(maxWidth: .infinity)
                .frame(minHeight: 46)
        }
        .tint(HafaTheme.accent)
        .disabled(isPoweringOnTV)
        .accessibilityIdentifier("retryConnectionButton")
    }

    /// Explains why connected controls are paused while the TV reports standby.
    private var standbyStatus: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(isDemo ? "The demo screen is off" : "Your TV is in standby", systemImage: "moon.zzz.fill")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(HafaTheme.primaryText)
            Text(isDemo ? "Turn it on to try the remote." : "Turn it on to use the remote.")
                .font(.subheadline)
                .foregroundStyle(HafaTheme.secondaryText)
            if offersPrimaryPowerOn {
                turnOnTVButton
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(HafaTheme.surface, in: RoundedRectangle(cornerRadius: 24))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("standbyStatus")
    }

    private var offersPowerOff: Bool { isConnected && powerState != .standby }

    /// Starts one cancellable power-on attempt for a remembered television.
    private func powerOnTV() {
        // The same eligibility as the toolbar: a pairing that needs repair gets no wake.
        guard canOfferPowerOn, powerOnTask == nil else { return }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        let powerOnID = UUID()
        activePowerOnID = powerOnID
        isPoweringOnTV = true
        powerFailure = nil
        powerOnTask = Task { @MainActor in
            defer {
                finishPowerOn(powerOnID)
            }
            do {
                try await powerOnAction()
            } catch is CancellationError {
                return
            } catch {
                guard activePowerOnID == powerOnID else { return }
                powerFailure = PowerFailure(
                    operation: .powerOn,
                    title: "Couldn’t Turn On TV",
                    message: powerOnFailureText
                )
                UINotificationFeedbackGenerator().notificationOccurred(.error)
            }
        }
    }

    /// Clears power-on progress only for the operation that still owns the screen.
    private func finishPowerOn(_ powerOnID: UUID) {
        guard activePowerOnID == powerOnID else { return }
        activePowerOnID = nil
        powerOnTask = nil
        isPoweringOnTV = false
    }

    /// Sends one confirmed power-off action and keeps delivery errors visible.
    private func powerOffTV() {
        guard isConnected, powerOffTask == nil else { return }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        let powerOffID = UUID()
        activePowerOffID = powerOffID
        isPoweringOffTV = true
        powerFailure = nil
        powerOffTask = Task { @MainActor in
            defer {
                finishPowerOff(powerOffID)
            }
            do {
                try await powerOffAction()
            } catch is CancellationError {
                return
            } catch {
                guard activePowerOffID == powerOffID else { return }
                powerFailure = PowerFailure(
                    operation: .powerOff,
                    title: "Couldn’t Send Power Off",
                    message: powerOffFailureText
                )
                UINotificationFeedbackGenerator().notificationOccurred(.error)
            }
        }
    }

    /// Clears power-off progress only for the operation that still owns the screen.
    private func finishPowerOff(_ powerOffID: UUID) {
        guard activePowerOffID == powerOffID else { return }
        activePowerOffID = nil
        powerOffTask = nil
        isPoweringOffTV = false
    }
}

/// A quiet pressed highlight for the navigation-bar TV switcher.
private struct HeaderSwitcherButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(
                RoundedRectangle(cornerRadius: 12)
                    .fill(configuration.isPressed ? HafaTheme.accent.opacity(0.14) : .clear)
            )
            .remotePressFeedback(isPressed: configuration.isPressed)
    }
}

private struct PowerFailure: Identifiable {
    let id = UUID()
    let operation: RemoteCommand
    let title: String
    let message: String
}

#if DEBUG
    struct RemoteControlTestHarness: View {
        @Environment(\.dynamicTypeSize) private var dynamicTypeSize
        let isConnected: Bool
        let isAwaitingApproval: Bool
        let powerOffFails: Bool
        var powerState: TVPowerState = .unknown
        var isAutomaticallyReconnecting = false
        @State private var lastCommand = "none"

        /// Builds the deterministic remote used by UI tests.
        var body: some View {
            NavigationStack {
                RemoteControlView(
                    tvName: "Living Room TV",
                    modelName: "Q70AA",
                    statusLabel:
                        isConnected
                        ? "Connected"
                        : isAwaitingApproval
                            ? "Pairing…" : isAutomaticallyReconnecting ? "Reconnecting…" : "Offline",
                    isConnected: isConnected,
                    powerState: powerState,
                    isReconnecting: isAwaitingApproval || isAutomaticallyReconnecting,
                    isAwaitingApproval: isAwaitingApproval,
                    capabilities: TVCapability.implemented(for: .samsung).union([.powerOn]),
                    canPowerOnTV: true,
                    powerOnWasVerified: false,
                    powerOnHelpText: "Requires the TV's network standby setting.",
                    powerOnFailureText: "The TV did not respond to power on.",
                    powerOffFailureText: "Hafa Remote could not deliver power off.",
                    // More Controls is part of the everyday layout, so the harness shows it too.
                    convenienceContext: RemoteConvenienceContext(
                        stableDeviceKey: "samsung:synthetic-harness", brand: .samsung
                    ) { _ in throw TVConvenienceError.unavailable }
                ) { command in
                    lastCommand = command.rawValue
                } textAction: { input in
                    lastCommand = "text:\(input.value.count)"
                } powerOnAction: {
                    lastCommand = "powerOn"
                } powerOffAction: {
                    if powerOffFails {
                        throw RemoteControlTestFailure.powerOff
                    }
                    lastCommand = "powerOff"
                } retry: {
                    lastCommand = "retry"
                } showTVSetup: {
                    lastCommand = "setup"
                }
            }
            .overlay(alignment: .bottomTrailing) {
                VStack {
                    Text(lastCommand)
                        .accessibilityIdentifier("lastRemoteCommand")
                    Text(dynamicTypeSize == .accessibility5 ? "accessibility5" : "not-largest")
                        .accessibilityIdentifier("currentDynamicTypeSize")
                }
                .font(.caption2)
                .opacity(0.01)
            }
        }
    }

    private enum RemoteControlTestFailure: Error {
        case powerOff
    }
#endif

private struct SamsungTextInputSheet: View {
    @Environment(\.dismiss) private var dismiss

    let tvName: String
    let isConnected: Bool
    var isDemo = false
    let send: @MainActor @Sendable (RemoteTextInput) async throws -> Void

    @State private var text = ""
    @State private var delivery = SamsungTextDeliveryController()
    /// Set while the demo clears its field after a send, so the receipt stays on screen.
    @State private var isClearingSentDemoText = false
    @FocusState private var isTextFieldFocused: Bool

    private var validatedInput: RemoteTextInput? {
        try? RemoteTextInput(text)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Text to send", text: $text)
                        .focused($isTextFieldFocused)
                        .textInputAutocapitalization(.sentences)
                        .autocorrectionDisabled(false)
                        .submitLabel(.send)
                        .onSubmit {
                            sendText()
                        }
                        .onChange(of: text) { _, newValue in
                            if newValue.count > RemoteTextInput.maximumCharacterCount {
                                text = String(newValue.prefix(RemoteTextInput.maximumCharacterCount))
                            }
                            if isClearingSentDemoText {
                                isClearingSentDemoText = false
                            } else {
                                delivery.clearResult()
                            }
                        }
                        .accessibilityIdentifier("remoteTextField")

                    Text("\(text.count) / \(RemoteTextInput.maximumCharacterCount)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                        .accessibilityLabel(
                            "\(text.count) of \(RemoteTextInput.maximumCharacterCount) characters")
                } header: {
                    Text("Send to \(tvName)")
                } footer: {
                    Text(
                        isDemo
                            ? "Demo text stays on this phone. The preview shows how many characters it received."
                            : "Open a text field on the TV first. Some apps and secure screens do not accept remote text."
                    )
                }

                if let resultMessage = delivery.result.map({ isDemo ? $0.demoMessage : $0.message }) {
                    Section {
                        Label(resultMessage, systemImage: "info.circle")
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("remoteTextResult")
                    }
                }

                Section {
                    Button {
                        sendText()
                    } label: {
                        HStack {
                            Spacer()
                            if delivery.isSending {
                                ProgressView()
                            } else {
                                Text("Send Text")
                                    .fontWeight(.semibold)
                            }
                            Spacer()
                        }
                    }
                    .disabled(validatedInput == nil || !isConnected || delivery.isSending)
                    .accessibilityIdentifier("sendRemoteTextButton")
                }
            }
            .scrollContentBackground(.hidden)
            .background(HafaTheme.canvas)
            .navigationTitle("TV Keyboard")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") {
                        delivery.cancel()
                        dismiss()
                    }
                }
            }
            .task {
                isTextFieldFocused = true
            }
        }
        .tint(HafaTheme.accent)
        .presentationDetents([.medium, .large])
        .onChange(of: delivery.result) { _, result in
            guard let result else { return }
            // Demo text is not kept once the demo has received it.
            if isDemo, result == .sent, !text.isEmpty {
                isClearingSentDemoText = true
                text = ""
            }
            UINotificationFeedbackGenerator().notificationOccurred(result.feedbackType)
            UIAccessibility.post(
                notification: .announcement, argument: isDemo ? result.demoMessage : result.message)
        }
        .onDisappear {
            delivery.cancel()
        }
    }

    private func sendText() {
        guard let input = validatedInput, isConnected else { return }
        delivery.send(input, using: send)
    }
}

enum SamsungTextDeliveryResult: Equatable {
    case sent
    case failed
    case requiresFocus

    var message: String {
        switch self {
        case .sent:
            "Sent to the TV. If nothing appeared, that TV screen does not accept remote text."
        case .requiresFocus:
            "Focus a text field on the TV, then send again. Remote text is unavailable on some secure screens."
        case .failed:
            "Text was not sent. Check the TV connection and try again."
        }
    }

    /// The offline demo reports only what happened on this phone.
    var demoMessage: String {
        switch self {
        case .sent: "The demo received your text. Nothing was sent to a TV."
        case .requiresFocus, .failed: message
        }
    }

    var feedbackType: UINotificationFeedbackGenerator.FeedbackType {
        switch self {
        case .sent: .success
        case .failed, .requiresFocus: .error
        }
    }
}

@MainActor
@Observable
final class SamsungTextDeliveryController {
    private(set) var isSending = false
    private(set) var result: SamsungTextDeliveryResult?

    private var activeDeliveryID: UUID?
    private var deliveryTask: Task<Void, Never>?

    func send(
        _ input: RemoteTextInput,
        using operation: @escaping @MainActor @Sendable (RemoteTextInput) async throws -> Void
    ) {
        guard deliveryTask == nil else { return }

        let deliveryID = UUID()
        activeDeliveryID = deliveryID
        isSending = true
        result = nil
        deliveryTask = Task { @MainActor [weak self] in
            do {
                try await operation(input)
                try Task.checkCancellation()
                self?.finish(deliveryID, with: .sent)
            } catch is CancellationError {
                self?.finish(deliveryID, with: nil)
            } catch TVConvenienceError.textFieldNotFocused {
                self?.finish(deliveryID, with: .requiresFocus)
            } catch {
                self?.finish(deliveryID, with: .failed)
            }
        }
    }

    func cancel() {
        activeDeliveryID = nil
        isSending = false
        let task = deliveryTask
        deliveryTask = nil
        task?.cancel()
    }

    func clearResult() {
        result = nil
    }

    private func finish(_ deliveryID: UUID, with result: SamsungTextDeliveryResult?) {
        guard activeDeliveryID == deliveryID else { return }
        activeDeliveryID = nil
        deliveryTask = nil
        isSending = false
        self.result = result
    }
}
