import SwiftUI

struct RemoteConvenienceContext {
    let stableDeviceKey: String
    let brand: TVBrand
    var preferences: TVConveniencePreferences? = nil
    let request: @MainActor @Sendable (TVConvenienceRequest) async throws -> TVConvenienceResponse
}

/// Optional features use the same selected session; nothing opens an external URL.
struct RemoteConveniencesView: View {
    @Environment(\.scenePhase) private var scenePhase
    let context: RemoteConvenienceContext
    let capabilities: Set<TVCapability>
    let isConnected: Bool
    let send: @MainActor @Sendable (RemoteCommand) async -> Void
    @State private var preferences: TVConveniencePreferences
    @State private var apps: [TVAppShortcut] = []
    @State private var inputs: [TVInputSource] = []
    @State private var job: Task<Void, Never>?
    @State private var jobID: UUID?
    /// The request in flight, so only its own section shows progress and the rest stays usable.
    @State private var pendingRequest: PendingRequest?
    @State private var commandJob: Task<Void, Never>?
    /// Bumped by `cancel()`; every queued key checks it, so cancelling stops the whole queue.
    @State private var commandGeneration = 0
    @State private var message: String?
    @State private var currentApp: TVAppShortcut?
    @State private var appName = ""
    @State private var isNamingApp = false

    init(
        context: RemoteConvenienceContext, capabilities: Set<TVCapability>, isConnected: Bool,
        send: @escaping @MainActor @Sendable (RemoteCommand) async -> Void
    ) {
        self.context = context
        self.capabilities = capabilities
        self.isConnected = isConnected
        self.send = send
        _preferences = State(initialValue: context.preferences ?? .shared)
    }

    var body: some View {
        Form {
            if !isConnected {
                Section {
                    Label("Reconnect to use these controls.", systemImage: "wifi.exclamationmark")
                        .foregroundStyle(HafaTheme.secondaryText)
                        .listRowBackground(HafaTheme.surface)
                }
            }
            // Favorites are what people come here for most, so they lead.
            if capabilities.contains(.favoriteApps) || context.brand == .samsung || context.brand == .vizio {
                Section {
                    ForEach(preferences.favorites(for: context.stableDeviceKey)) { app in
                        appRow(app, favorited: true, inFavorites: true)
                    }
                    if preferences.favorites(for: context.stableDeviceKey).isEmpty {
                        Text("Choose a favorite below for this TV.").foregroundStyle(HafaTheme.secondaryText)
                            .listRowBackground(HafaTheme.surface)
                    }
                } header: {
                    Text("Favorite Apps")
                        .foregroundStyle(HafaTheme.secondaryText)
                } footer: {
                    Text(
                        "Favorites stay on this phone and belong to this TV. A sent launch request does not confirm that the app opened."
                    )
                    .foregroundStyle(HafaTheme.secondaryText)
                }
            }
            if capabilities.contains(.sourceMenu) {
                Section {
                    commandButton(.inputSource, name: "Open TV Inputs", symbol: "rectangle.on.rectangle")
                    if capabilities.contains(.inputSelection) || context.brand == .vizio {
                        ForEach(inputs) { input in
                            Button(input.name) { perform(.selectInput(input)) }
                                .frame(minHeight: 44)
                                .disabled(job != nil)
                                .accessibilityIdentifier("convenienceInput-\(input.value)")
                                .listRowBackground(HafaTheme.surface)
                        }
                        if pendingRequest == .inputs { loadingRow("Loading inputs…") }
                        Button("Refresh Inputs", systemImage: "arrow.clockwise") { perform(.inputs) }
                            .frame(minHeight: 44)
                            .disabled(job != nil)
                            .listRowBackground(HafaTheme.surface)
                    }
                } header: {
                    Text("Inputs")
                        .foregroundStyle(HafaTheme.secondaryText)
                }
            }
            if capabilities.contains(.channels) {
                Section {
                    commandButton(.channelUp, name: "Channel Up", symbol: "plus")
                    commandButton(.channelDown, name: "Channel Down", symbol: "minus")
                    if capabilities.contains(.guide) {
                        commandButton(.guide, name: "TV Guide", symbol: "list.bullet.rectangle")
                    }
                    if capabilities.contains(.numberPad) {
                        // Phone keypad order: 1–9, then 0 centered on the last row.
                        Grid(horizontalSpacing: 8, verticalSpacing: 8) {
                            ForEach(Self.keypadRows, id: \.self) { row in
                                GridRow {
                                    ForEach(Array(row.enumerated()), id: \.offset) { _, command in
                                        if let command {
                                            digitButton(command)
                                        } else {
                                            Color.clear.frame(height: 48).accessibilityHidden(true)
                                        }
                                    }
                                }
                            }
                        }
                        .listRowBackground(HafaTheme.surface)
                    }
                } header: {
                    Text("Channels")
                        .foregroundStyle(HafaTheme.secondaryText)
                }
            }
            // The full list stays below the everyday controls.
            if capabilities.contains(.favoriteApps) || context.brand == .samsung || context.brand == .vizio {
                if context.brand == .vizio {
                    Section {
                        Button("Save Current TV App", systemImage: "star") { perform(.currentApp) }
                            .frame(minHeight: 44)
                            .disabled(job != nil)
                            .listRowBackground(HafaTheme.surface)
                    } footer: {
                        Text(
                            "Open an app on the TV first, then save its launch configuration. Apps requiring a media or casting payload cannot be saved."
                        )
                        .foregroundStyle(HafaTheme.secondaryText)
                    }
                } else {
                    Section {
                        ForEach(apps) { app in
                            appRow(
                                app,
                                favorited: preferences.favorites(for: context.stableDeviceKey).contains(
                                    where: { $0.target == app.target }))
                        }
                        if pendingRequest == .apps { loadingRow("Loading apps…") }
                        Button("Refresh Apps", systemImage: "arrow.clockwise") { perform(.apps) }
                            .frame(minHeight: 44)
                            .disabled(job != nil)
                            .listRowBackground(HafaTheme.surface)
                    } header: {
                        Text(context.brand == .sony ? "Configured App Links" : "Apps Reported by TV")
                            .foregroundStyle(HafaTheme.secondaryText)
                    } footer: {
                        Text(
                            context.brand == .sony
                                ? "These links are not an installed-app inventory. Test each on your TV before saving it as a favorite."
                                : "Some TVs do not provide an app list. Ordinary remote controls remain available."
                        )
                        .foregroundStyle(HafaTheme.secondaryText)
                    }
                }
            }
            if context.brand == .sony {
                Section {
                    Toggle(
                        "Remote Keyboard",
                        isOn: Binding(
                            get: { preferences.keyboardEnabled(for: context.stableDeviceKey) },
                            set: { perform(.setKeyboardEnabled($0)) }
                        )
                    )
                    .disabled(job != nil)
                    .accessibilityIdentifier("remoteKeyboardPreference")
                    .listRowBackground(HafaTheme.surface)
                } footer: {
                    Text(
                        "Turn off if the TV's onscreen keyboard becomes unavailable. Text requires a newly focused TV field and current protocol counters."
                    )
                    .foregroundStyle(HafaTheme.secondaryText)
                }
            }
            if pendingRequest == .other {
                Section { loadingRow("Requesting from TV…") }
            }
            if let message {
                Section {
                    Text(message).foregroundStyle(HafaTheme.secondaryText).accessibilityIdentifier(
                        "convenienceResult"
                    )
                    .listRowBackground(HafaTheme.surface)
                }
            }
        }
        .disabled(!isConnected)
        .scrollContentBackground(.hidden)
        .background(HafaTheme.canvas)
        .navigationTitle("More Controls")
        .tint(HafaTheme.accent)
        .task(id: context.stableDeviceKey) {
            // A different TV never inherits the previous one's lists, results or queued keys.
            cancel()
            apps = []
            inputs = []
            message = nil
            if isConnected
                && (context.brand == .samsung
                    || (capabilities.contains(.favoriteApps) && context.brand == .sony))
            {
                perform(.apps)
            } else if isConnected, context.brand == .vizio {
                perform(.inputs)
            }
        }
        .onDisappear { cancel() }
        .onChange(of: isConnected) { _, connected in if !connected { cancel() } }
        .onChange(of: scenePhase) { _, phase in if phase != .active { cancel() } }
        .alert("Name this favorite", isPresented: $isNamingApp) {
            TextField("App name", text: $appName)
            Button("Save") {
                guard let currentApp, let named = try? TVAppShortcut(name: appName, target: currentApp.target)
                else { return }
                if !preferences.favorites(for: context.stableDeviceKey).contains(where: {
                    $0.target == named.target
                }) {
                    do { try preferences.toggleFavorite(named, for: context.stableDeviceKey) } catch {
                        message = "This favorite could not be saved."
                    }
                }
                self.currentApp = nil
                appName = ""
            }
            Button("Cancel", role: .cancel) {
                currentApp = nil
                appName = ""
            }
        } message: {
            Text("The name is saved only on this phone.")
        }
    }

    static let keypadRows: [[RemoteCommand?]] = [
        [.digit1, .digit2, .digit3], [.digit4, .digit5, .digit6], [.digit7, .digit8, .digit9],
        [nil, .digit0, nil],
    ]

    private enum PendingRequest { case apps, inputs, other }

    private func digitButton(_ command: RemoteCommand) -> some View {
        Button {
            sendCommand(command)
        } label: {
            Text(String(command.digit ?? 0))
                .font(.title3.weight(.semibold))
                .frame(maxWidth: .infinity, minHeight: 48)
                .contentShape(.rect)
        }
        .buttonStyle(.bordered)
        .accessibilityLabel("TV digit \(command.digit ?? 0)")
        .accessibilityIdentifier("convenience-\(command.rawValue)")
    }

    private func loadingRow(_ title: String) -> some View {
        ProgressView(title)
            .foregroundStyle(HafaTheme.secondaryText)
            .frame(minHeight: 44)
            .listRowBackground(HafaTheme.surface)
    }

    private func commandButton(_ command: RemoteCommand, name: String, symbol: String) -> some View {
        Button(name, systemImage: symbol) { sendCommand(command) }
            .frame(minHeight: 44)
            .accessibilityIdentifier("convenience-\(command.rawValue)")
            .listRowBackground(HafaTheme.surface)
    }

    private func appRow(_ app: TVAppShortcut, favorited: Bool, inFavorites: Bool = false) -> some View {
        HStack {
            Button {
                perform(.launch(app))
            } label: {
                Text(app.name)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(.rect)
            }
            .buttonStyle(.borderless)
            .accessibilityHint("Requests this app on the selected TV.")
            .accessibilityIdentifier("\(inFavorites ? "favorite" : "available")App-\(app.name)")
            .disabled(
                job != nil
                    || !capabilities.contains(.favoriteApps)
                        && !apps.contains(where: { $0.target == app.target })
                        && !(inFavorites && context.brand == .vizio && app.target.brand == .vizio
                            && app.target.isValid)
            )
            Button {
                do { try preferences.toggleFavorite(app, for: context.stableDeviceKey) } catch {
                    message = "This favorite could not be saved. Keep up to 12 favorites per TV."
                }
            } label: {
                Image(systemName: favorited ? "star.fill" : "star")
                    .frame(width: 44, height: 44)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("\(favorited ? "Remove" : "Save") \(app.name) favorite")
            .accessibilityIdentifier("toggleFavorite-\(inFavorites ? "favorite" : "available")-\(app.name)")
        }
        .listRowBackground(HafaTheme.surface)
    }

    /// Remote keys stay usable while a list loads; the session keeps them in order.
    private func sendCommand(_ command: RemoteCommand) {
        guard isConnected, scenePhase == .active else { return }
        let previous = commandJob
        let queuedGeneration = commandGeneration
        commandJob = Task { @MainActor in
            await previous?.value
            guard !Task.isCancelled, commandGeneration == queuedGeneration, isConnected,
                scenePhase == .active
            else { return }
            await send(command)
        }
    }

    private func perform(_ request: TVConvenienceRequest) {
        guard job == nil, isConnected, scenePhase == .active else { return }
        let id = UUID()
        jobID = id
        message = nil
        pendingRequest =
            switch request {
            case .apps: .apps
            case .inputs: .inputs
            default: .other
            }
        job = Task { @MainActor in
            defer {
                if jobID == id {
                    jobID = nil
                    job = nil
                    pendingRequest = nil
                }
            }
            do {
                let response = try await context.request(request)
                try Task.checkCancellation()
                guard jobID == id else { return }
                switch response {
                case .apps(let list):
                    apps = list
                    if list.isEmpty { message = "No apps were reported by this TV." }
                case .inputs(let list): inputs = list
                case .currentApp(let app):
                    guard let app else {
                        message =
                            "No app launch configuration is available. Open an app on the TV and try again."
                        return
                    }
                    currentApp = app
                    appName = ""
                    isNamingApp = true
                case .sent:
                    if case .setKeyboardEnabled(let enabled) = request {
                        try preferences.setKeyboardEnabled(enabled, for: context.stableDeviceKey)
                        message =
                            enabled
                            ? "Remote keyboard enabled when the TV supports it." : "Remote keyboard disabled."
                    } else {
                        message = "Request sent. Check the TV for the result."
                    }
                }
            } catch is CancellationError {} catch {
                guard jobID == id else { return }
                message =
                    (error as? TVConvenienceError)?.errorDescription
                    ?? "The TV could not provide this feature. Reconnect and try again."
            }
        }
    }

    private func cancel() {
        jobID = nil
        job?.cancel()
        job = nil
        pendingRequest = nil
        commandGeneration += 1
        commandJob?.cancel()
        commandJob = nil
        currentApp = nil
        appName = ""
        isNamingApp = false
    }
}

struct RemoteSwipeControl: View {
    @Environment(\.scenePhase) private var scenePhase
    let isEnabled: Bool
    let action: @MainActor @Sendable (RemoteCommand) async -> Void
    var submitCommand: RemoteControlInput? = nil
    @State private var commandTask: Task<Void, Never>?
    @State private var lifetime = RemoteInputLifetime(coalescesRepeats: false)
    @State private var dragProgress = RemoteSwipeProgress()
    /// True for the whole life of one touch, and reset by SwiftUI even when the system cancels it.
    @GestureState private var isTouching = false
    /// Set when the remote stops mid-touch; the rest of that touch is ignored.
    @State private var ignoresCurrentTouch = false
    @State private var stepCount = 0

    var body: some View {
        // A circle matches the direction pad and leaves the corner free for the mode switch.
        Circle()
            .fill(HafaTheme.surface)
            .overlay {
                Circle().strokeBorder(HafaTheme.controlBorder, lineWidth: 1)
            }
            .overlay {
                VStack(spacing: 12) {
                    Image(systemName: "hand.draw").font(.title)
                    Text("Swipe to move · Tap to select")
                        .font(.subheadline)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .foregroundStyle(HafaTheme.secondaryText)
                .padding(40)
            }
            .aspectRatio(1, contentMode: .fit)
            .contentShape(Circle())
            // One gesture tracks the touch from finger-down, so stopping mid-touch (disconnect,
            // background) ignores the rest of it, whether it turns into a drag or a tap.
            .gesture(
                DragGesture(minimumDistance: 0)
                    .updating($isTouching) { _, touching, _ in touching = true }
                    .onChanged { value in
                        guard isEnabled, !ignoresCurrentTouch else { return }
                        for command in dragProgress.advance(
                            horizontal: value.translation.width, vertical: value.translation.height)
                        {
                            send(command)
                        }
                    }
                    .onEnded { value in
                        guard isEnabled, !ignoresCurrentTouch else { return }
                        // A tap is judged over the whole touch, so a swipe that returns near
                        // its start never also selects.
                        let wasTap =
                            dragProgress.isTap
                            && max(abs(value.translation.width), abs(value.translation.height)) < 10
                        let moves = dragProgress.finish(
                            horizontal: value.translation.width, vertical: value.translation.height)
                        if wasTap {
                            send(.select)
                        }
                        for command in moves { send(command) }
                    }
            )
            .onChange(of: isTouching) { _, touching in
                // Every touch, finished or cancelled, starts the next one from zero.
                if !touching {
                    dragProgress = RemoteSwipeProgress()
                    ignoresCurrentTouch = false
                }
            }
            .sensoryFeedback(.selection, trigger: stepCount)
            .opacity(isEnabled ? 1 : 0.4)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Swipe navigation")
            .accessibilityHint("Use direction buttons for individual accessible direction controls.")
            .accessibilityActions {
                // Offline, VoiceOver hears a dimmed control instead of actions that do nothing.
                if isEnabled {
                    Button("Up") { send(.up) }
                    Button("Down") { send(.down) }
                    Button("Left") { send(.left) }
                    Button("Right") { send(.right) }
                    Button("Select") { send(.select) }
                }
            }
            .accessibilityValue(isEnabled ? "" : "Unavailable")
            .accessibilityIdentifier("remoteSwipeControl")
            .onDisappear { stop() }
            .onChange(of: isEnabled) { _, _ in stop() }
            .onChange(of: scenePhase) { _, phase in
                if phase != .active { stop() }
            }
    }

    /// Queues each move behind the previous one so a fast swipe never reorders or drops steps.
    private func send(_ command: RemoteCommand) {
        guard isEnabled, scenePhase == .active else { return }
        stepCount += 1
        if let submitCommand {
            submitCommand(command, lifetime)
            return
        }
        let previous = commandTask
        let queuedLifetime = lifetime
        commandTask = Task { @MainActor in
            await previous?.value
            guard !Task.isCancelled, queuedLifetime.isActive else { return }
            await action(command)
        }
    }

    private func stop() {
        lifetime.release()
        lifetime = RemoteInputLifetime(coalescesRepeats: false)
        commandTask = nil
        dragProgress = RemoteSwipeProgress()
        if isTouching { ignoresCurrentTouch = true }
    }
}
