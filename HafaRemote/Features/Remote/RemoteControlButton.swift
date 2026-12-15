import SwiftUI
import UIKit

/// The silhouette a remote control draws behind its symbol.
enum RemoteControlShape {
    case circle
    case roundedRectangle
    /// No surface of its own; the pressed state fills the container's clipped area.
    case bare
}

typealias RemoteControlInput = @MainActor @Sendable (RemoteCommand, RemoteInputLifetime?) -> Void

struct RemoteControlButton: View {
    @Environment(\.scenePhase) private var scenePhase
    let command: RemoteCommand
    let systemImage: String
    let accessibilityLabel: String
    let accessibilityHint: String
    let isEnabled: Bool
    var role: ButtonRole?
    var size: CGFloat = 64
    var repeatsWhileHeld = false
    var title: String?
    var isPrimary = false
    var shape: RemoteControlShape = .roundedRectangle
    /// Stretches the target to the full width it is offered, as each half of the volume rocker does.
    var fillsWidth = false
    let action: RemoteControlInput

    @State private var repeatFeedback = RemoteRepeatFeedback()

    var body: some View {
        Button(role: role) {
            sendOnce()
        } label: {
            Group {
                if let title {
                    Text(title)
                        .font(.headline.weight(.bold))
                } else {
                    Image(systemName: systemImage)
                        .font(.title3.weight(.semibold))
                }
            }
            .remoteSymbolSizeLimit()
            .frame(minWidth: max(size, 44), maxWidth: fillsWidth ? .infinity : nil, minHeight: max(size, 44))
        }
        .buttonStyle(
            RemoteControlButtonStyle(role: role, isPrimary: isPrimary, shape: shape) { pressed in
                if canRepeat, !pressed || (isEnabled && scenePhase == .active) {
                    repeatFeedback.pressChanged(pressed)
                }
            }
        )
        .buttonRepeatBehavior(canRepeat ? .enabled : .disabled)
        .onChange(of: isEnabled) { _, enabled in if !enabled { repeatFeedback.invalidatePress() } }
        .onChange(of: scenePhase) { _, phase in if phase != .active { repeatFeedback.invalidatePress() } }
        .onDisappear { repeatFeedback.resetPress() }
        .disabled(!isEnabled)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityHint(accessibilityHint)
        .accessibilityIdentifier("remote-\(command.rawValue)")
        .accessibilityAction { sendOnce(isAccessibilityActivation: true) }
        .sensoryFeedback(.selection, trigger: repeatFeedback.ticks)
    }

    private var canRepeat: Bool { repeatsWhileHeld && command.supportsRepeat }

    private func sendOnce(isAccessibilityActivation: Bool = false) {
        guard isEnabled, scenePhase == .active else { return }
        let hold =
            canRepeat ? repeatFeedback.activation(isAccessibilityActivation: isAccessibilityActivation) : nil
        guard hold?.isActive != false else { return }
        action(command, hold)
    }
}

struct RemoteControlButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var role: ButtonRole? = nil
    var isPrimary = false
    var shape: RemoteControlShape = .roundedRectangle
    var onPressChange: (@MainActor (Bool) -> Void)? = nil

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(
                role == .destructive ? Color.red : isPrimary ? HafaTheme.onAccent : HafaTheme.primaryText
            )
            .background { surface(isPressed: configuration.isPressed) }
            .contentShape(contentShape)
            .scaleEffect(configuration.isPressed && !reduceMotion && shape != .bare ? 0.94 : 1)
            .opacity(isEnabled ? 1 : 0.42)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: configuration.isPressed)
            .remotePressFeedback(isPressed: configuration.isPressed)
            .onChange(of: configuration.isPressed) { _, pressed in onPressChange?(pressed) }
    }

    @ViewBuilder
    private func surface(isPressed: Bool) -> some View {
        let fill = backgroundColor(isPressed: isPressed)
        switch shape {
        case .circle:
            Circle().fill(fill)
                .overlay { Circle().strokeBorder(HafaTheme.controlBorder, lineWidth: 1) }
        case .roundedRectangle:
            RoundedRectangle(cornerRadius: 18).fill(fill)
                .overlay {
                    RoundedRectangle(cornerRadius: 18).strokeBorder(HafaTheme.controlBorder, lineWidth: 1)
                }
        case .bare:
            Rectangle().fill(isPressed ? HafaTheme.accent.opacity(0.18) : .clear)
        }
    }

    private var contentShape: AnyShape {
        switch shape {
        case .circle: AnyShape(Circle())
        case .roundedRectangle: AnyShape(RoundedRectangle(cornerRadius: 18))
        case .bare: AnyShape(Rectangle())
        }
    }

    private func backgroundColor(isPressed: Bool) -> Color {
        if role == .destructive {
            return Color.red.opacity(isPressed ? 0.28 : 0.14)
        }
        if isPrimary { return isPressed ? HafaTheme.accentPressed : HafaTheme.accent }
        return isPressed ? HafaTheme.accent.opacity(0.18) : HafaTheme.surface
    }
}

/// Counts the repeats of one held press, so each step after the first gets a light tick; the
/// first step already played the touch-down tap, and a new press starts over.
struct RemoteRepeatFeedback {
    private(set) var ticks = 0
    private var hold: RemoteInputLifetime?
    private var hasActivated = false

    mutating func pressChanged(_ pressed: Bool) {
        if pressed {
            if hold?.isActive != true {
                hold = RemoteInputLifetime()
                hasActivated = false
            }
        } else {
            resetPress()
        }
    }

    func invalidatePress() {
        hold?.release()
    }

    mutating func resetPress() {
        invalidatePress()
        hold = nil
        hasActivated = false
    }

    /// The first native activation is a tap. VoiceOver also uses this path without a press.
    mutating func activation(isAccessibilityActivation: Bool = false) -> RemoteInputLifetime? {
        guard !isAccessibilityActivation, let hold else { return nil }
        // Keep an invalidated owner until SwiftUI reports the end of this physical press.
        guard hold.isActive else { return hold }
        if !hasActivated {
            hasActivated = true
            return nil
        }
        ticks += 1
        return hold
    }
}

extension View {
    /// Keeps a symbol inside its fixed-size control at the largest text sizes; the control itself
    /// grows instead, and every control keeps a spoken label.
    func remoteSymbolSizeLimit() -> some View {
        dynamicTypeSize(...DynamicTypeSize.xxxLarge)
    }

    /// Plays a light tap the moment a control is touched, before the command is sent on release,
    /// so the remote feels as immediate as a physical button.
    func remotePressFeedback(isPressed: Bool) -> some View {
        sensoryFeedback(.impact(weight: .light), trigger: isPressed) { _, isPressed in isPressed }
    }
}

/// A circular four-way pad with a center Select target, drawn as one sculpted control.
///
/// Each direction owns a quarter of the ring, so a thumb that lands anywhere in that wedge
/// moves focus that way; the hit areas never overlap the center target.
struct DirectionPad: View {
    @Environment(\.scenePhase) private var scenePhase
    let isEnabled: Bool
    let action: RemoteControlInput

    /// One counter per wedge, so overlapping presses keep their own repeat ticks.
    @State private var repeatFeedback: [DirectionPadSector: RemoteRepeatFeedback] = [:]

    /// The center target's share of the pad's diameter.
    static let centerRatio: CGFloat = 0.38

    var body: some View {
        GeometryReader { proxy in
            let side = min(proxy.size.width, proxy.size.height)
            let padSize = CGSize(width: side, height: side)
            let centerDiameter = side * Self.centerRatio
            ZStack(alignment: .topLeading) {
                Circle().fill(HafaTheme.surface)
                DirectionPadDividers(innerRatio: Self.centerRatio)
                    .stroke(HafaTheme.controlBorder.opacity(0.45), lineWidth: 1)
                ForEach(DirectionPadSector.allCases) { sector in
                    let box = sector.bounds(in: padSize, innerRatio: Self.centerRatio)
                    sectorButton(sector, padSize: padSize, box: box)
                        .frame(width: box.width, height: box.height)
                        .offset(x: box.minX, y: box.minY)
                }
                RemoteControlButton(
                    command: .select,
                    systemImage: "circle.inset.filled",
                    accessibilityLabel: "Select",
                    accessibilityHint: "Activates the focused item.",
                    isEnabled: isEnabled,
                    size: centerDiameter,
                    title: "OK",
                    isPrimary: true,
                    shape: .circle,
                    action: action
                )
                .frame(width: centerDiameter, height: centerDiameter)
                .offset(x: (side - centerDiameter) / 2, y: (side - centerDiameter) / 2)
                .accessibilitySortPriority(DirectionPadSector.selectSortPriority)
                Circle().strokeBorder(HafaTheme.controlBorder, lineWidth: 1)
                    .allowsHitTesting(false)
            }
            .frame(width: side, height: side)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .aspectRatio(1, contentMode: .fit)
        .sensoryFeedback(.selection, trigger: repeatFeedback.values.reduce(0) { $0 + $1.ticks })
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Navigation controls")
        .accessibilityIdentifier("remoteNavigationGroup")
        .onChange(of: isEnabled) { _, enabled in if !enabled { invalidatePresses() } }
        .onChange(of: scenePhase) { _, phase in if phase != .active { invalidatePresses() } }
        .onDisappear {
            for sector in DirectionPadSector.allCases {
                repeatFeedback[sector]?.resetPress()
            }
        }
    }

    private func invalidatePresses() {
        for sector in DirectionPadSector.allCases {
            repeatFeedback[sector]?.invalidatePress()
        }
    }

    /// Each wedge is laid out in its own bounding box, so its accessibility frame and center
    /// point belong to that direction rather than the whole pad.
    private func sectorButton(_ sector: DirectionPadSector, padSize: CGSize, box: CGRect) -> some View {
        let symbolCenter = sector.symbolCenter(in: padSize, innerRatio: Self.centerRatio)
        return Button {
            send(sector)
        } label: {
            Image(systemName: sector.systemImage)
                .font(.title2.weight(.semibold))
                .remoteSymbolSizeLimit()
                .foregroundStyle(HafaTheme.primaryText)
                .position(x: symbolCenter.x - box.minX, y: symbolCenter.y - box.minY)
        }
        .buttonStyle(
            DirectionPadSectorStyle(
                wedge: DirectionPadSectorShape(
                    sector: sector, innerRatio: Self.centerRatio, padSize: padSize, origin: box.origin)
            ) { pressed in
                if !pressed || (isEnabled && scenePhase == .active) {
                    repeatFeedback[sector, default: RemoteRepeatFeedback()].pressChanged(pressed)
                }
            }
        )
        .buttonRepeatBehavior(.enabled)
        .disabled(!isEnabled)
        .accessibilityLabel(sector.accessibilityLabel)
        .accessibilityHint(sector.accessibilityHint)
        .accessibilityIdentifier("remote-\(sector.command.rawValue)")
        .accessibilitySortPriority(sector.sortPriority)
        .accessibilityAction { send(sector, isAccessibilityActivation: true) }
    }

    private func send(_ sector: DirectionPadSector, isAccessibilityActivation: Bool = false) {
        guard isEnabled, scenePhase == .active else { return }
        let hold = repeatFeedback[sector, default: RemoteRepeatFeedback()]
            .activation(isAccessibilityActivation: isAccessibilityActivation)
        guard hold?.isActive != false else { return }
        action(sector.command, hold)
    }
}

enum DirectionPadSector: CaseIterable, Identifiable {
    case up, left, right, down

    var id: Self { self }

    /// VoiceOver reads the pad as up, left, Select, right, down.
    static let selectSortPriority: Double = 3

    var command: RemoteCommand {
        switch self {
        case .up: .up
        case .left: .left
        case .right: .right
        case .down: .down
        }
    }

    var systemImage: String {
        switch self {
        case .up: "chevron.up"
        case .left: "chevron.left"
        case .right: "chevron.right"
        case .down: "chevron.down"
        }
    }

    var accessibilityLabel: String {
        switch self {
        case .up: "Navigate up"
        case .left: "Navigate left"
        case .right: "Navigate right"
        case .down: "Navigate down"
        }
    }

    var accessibilityHint: String {
        switch self {
        case .up: "Moves focus up. Hold to repeat."
        case .left: "Moves focus left. Hold to repeat."
        case .right: "Moves focus right. Hold to repeat."
        case .down: "Moves focus down. Hold to repeat."
        }
    }

    var sortPriority: Double {
        switch self {
        case .up: 5
        case .left: 4
        case .right: 2
        case .down: 1
        }
    }

    /// The wedge's middle angle in screen coordinates, where positive angles turn clockwise.
    var centerAngle: Angle {
        switch self {
        case .right: .degrees(0)
        case .down: .degrees(90)
        case .left: .degrees(180)
        case .up: .degrees(270)
        }
    }

    /// The smallest rectangle around this wedge, in the pad's coordinates.
    func bounds(in size: CGSize, innerRatio: CGFloat) -> CGRect {
        let outer = min(size.width, size.height) / 2
        let inner = outer * innerRatio
        let diagonal = CGFloat(0.5).squareRoot()
        let near = outer - inner * diagonal
        let side = outer * diagonal
        switch self {
        case .up: return CGRect(x: outer - side, y: 0, width: side * 2, height: near)
        case .down: return CGRect(x: outer - side, y: outer * 2 - near, width: side * 2, height: near)
        case .left: return CGRect(x: 0, y: outer - side, width: near, height: side * 2)
        case .right: return CGRect(x: outer * 2 - near, y: outer - side, width: near, height: side * 2)
        }
    }

    /// Places the chevron halfway across the ring.
    func symbolCenter(in size: CGSize, innerRatio: CGFloat) -> CGPoint {
        let outer = min(size.width, size.height) / 2
        let radius = (outer + outer * innerRatio) / 2
        let radians = centerAngle.radians
        return CGPoint(
            x: size.width / 2 + radius * cos(radians),
            y: size.height / 2 + radius * sin(radians)
        )
    }
}

/// One quarter of the pad's ring, from the center target's edge to the pad's rim, drawn in a
/// box whose top-left corner sits at `origin` within the pad.
struct DirectionPadSectorShape: Shape {
    let sector: DirectionPadSector
    let innerRatio: CGFloat
    let padSize: CGSize
    let origin: CGPoint

    func path(in rect: CGRect) -> Path {
        let center = CGPoint(
            x: rect.minX + padSize.width / 2 - origin.x, y: rect.minY + padSize.height / 2 - origin.y)
        let outer = min(padSize.width, padSize.height) / 2
        let inner = outer * innerRatio
        let start = sector.centerAngle - .degrees(45)
        let end = sector.centerAngle + .degrees(45)
        var path = Path()
        path.addArc(center: center, radius: outer, startAngle: start, endAngle: end, clockwise: false)
        path.addArc(center: center, radius: inner, startAngle: end, endAngle: start, clockwise: true)
        path.closeSubpath()
        return path
    }
}

/// Hairlines between the pad's four wedges.
struct DirectionPadDividers: Shape {
    let innerRatio: CGFloat

    func path(in rect: CGRect) -> Path {
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let outer = min(rect.width, rect.height) / 2
        let inner = outer * innerRatio
        var path = Path()
        for degrees in stride(from: 45.0, to: 360, by: 90) {
            let radians = Angle.degrees(degrees).radians
            path.move(to: CGPoint(x: center.x + inner * cos(radians), y: center.y + inner * sin(radians)))
            path.addLine(to: CGPoint(x: center.x + outer * cos(radians), y: center.y + outer * sin(radians)))
        }
        return path
    }
}

private struct DirectionPadSectorStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var isEnabled

    let wedge: DirectionPadSectorShape
    let onPressChange: @MainActor (Bool) -> Void

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background {
                wedge.fill(configuration.isPressed ? HafaTheme.accent.opacity(0.2) : .clear)
            }
            .contentShape(wedge)
            .opacity(isEnabled ? 1 : 0.42)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.1), value: configuration.isPressed)
            .remotePressFeedback(isPressed: configuration.isPressed)
            .onChange(of: configuration.isPressed) { _, pressed in onPressChange(pressed) }
    }
}
