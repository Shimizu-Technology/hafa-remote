import SwiftUI
import UIKit

/// Release-compatible exploration on the real remote, always visibly separated from TV control.
/// Every control drives `DemoRemoteModel` only; no driver, discovery, or credential is involved.
struct DemoRemoteView: View {
    @State private var model = DemoRemoteModel()

    var body: some View {
        RemoteControlView(
            tvName: model.tvName,
            modelName: model.modelName,
            statusLabel: "Offline demo",
            isConnected: true,
            powerState: model.isPoweredOn ? .on : .standby,
            isReconnecting: false,
            isAwaitingApproval: false,
            recoveryActions: [],
            capabilities: model.capabilities,
            canPowerOnTV: true,
            powerOnWasVerified: false,
            powerOnHelpText: "In the demo, power only changes the preview on this phone.",
            powerOnFailureText: "The demo could not change its preview.",
            powerOffFailureText: "The demo could not change its preview.",
            demoScreen: AnyView(DemoScreenPreview(model: model)),
            navigationTitle: "Try the Remote"
        ) { command in
            model.send(command)
        } textAction: { input in
            model.sendText(input)
        } powerOnAction: {
            model.send(.powerOn)
        } powerOffAction: {
            model.send(.powerOff)
        } retry: {
        } showTVSetup: {
        }
        .onAppear { model = DemoRemoteModel() }
    }
}

/// A compact simulated TV screen above the demo remote, labeled as offline.
private struct DemoScreenPreview: View {
    let model: DemoRemoteModel

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 6), count: DemoRemoteModel.columns)

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Label("Offline Demo", systemImage: "play.rectangle")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(HafaTheme.accent)
                    .accessibilityIdentifier("offlineDemoLabel")
                Spacer(minLength: 8)
                if model.isPoweredOn {
                    Label(
                        "Volume \(model.volume)\(model.isMuted ? ", muted" : "")",
                        systemImage: model.isMuted ? "speaker.slash" : "speaker.wave.2"
                    )
                    .font(.caption)
                    .foregroundStyle(HafaTheme.secondaryText)
                    .accessibilityIdentifier("demoVolumeState")
                }
            }
            if model.isPoweredOn {
                LazyVGrid(columns: columns, spacing: 6) {
                    ForEach(Array(model.tiles.enumerated()), id: \.offset) { index, title in
                        let isFocused = model.focusedTile == index
                        Text(title)
                            .font(.caption.weight(.semibold))
                            .lineLimit(2)
                            .minimumScaleFactor(0.7)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.horizontal, 4)
                            .frame(maxWidth: .infinity, minHeight: 30)
                            .background(
                                isFocused ? HafaTheme.accent.opacity(0.18) : HafaTheme.canvas,
                                in: RoundedRectangle(cornerRadius: 8)
                            )
                            .overlay {
                                if isFocused {
                                    RoundedRectangle(cornerRadius: 8)
                                        .strokeBorder(HafaTheme.accent, lineWidth: 2)
                                }
                            }
                            .accessibilityLabel(isFocused ? "\(title), focused" : title)
                    }
                }
            } else {
                Label("Demo screen off", systemImage: "tv")
                    .font(.subheadline)
                    .foregroundStyle(HafaTheme.secondaryText)
                    .frame(maxWidth: .infinity, minHeight: 66)
                    .accessibilityIdentifier("demoPowerState")
            }
            Text(model.activity)
                .font(.caption)
                .foregroundStyle(HafaTheme.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("demoActivity")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(HafaTheme.surface, in: RoundedRectangle(cornerRadius: 20))
        .onChange(of: model.focusedTile) { _, tile in
            // VoiceOver focus stays on the pad, so speak the newly focused tile.
            UIAccessibility.post(notification: .announcement, argument: "\(model.tiles[tile]) focused")
        }
    }
}
