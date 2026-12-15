import Foundation
import Observation

/// An isolated simulator of ordinary commands, never a TVDriver or saved device.
@MainActor
@Observable
final class DemoRemoteModel {
    let tvName = "Demo TV"
    let modelName = "Offline preview"
    let capabilities: Set<TVCapability> = [
        .navigation, .volume, .mute, .playback, .textInput, .powerOn, .powerOff,
    ]
    let tiles = ["Watch", "Listen", "Explore", "Relax", "Favorites", "Settings"]
    /// The preview lays tiles out in rows of this many, so Up and Down move by a row.
    static let columns = 3
    private(set) var isPoweredOn = true
    private(set) var volume = 20
    private(set) var isMuted = false
    private(set) var isPlaying = false
    private(set) var focusedTile = 0
    private(set) var activity = "Try the remote below. Nothing is sent to a TV."
    private(set) var textCharacterCount = 0

    func send(_ command: RemoteCommand) {
        if command == .powerOn {
            isPoweredOn = true
            activity = "Demo screen turned on."
            return
        }
        guard isPoweredOn else { return }
        switch command {
        case .powerOff:
            isPoweredOn = false
            isPlaying = false
            activity = "Demo screen turned off."
        // Up and Down stay in the column and stop at the grid's edge.
        case .up: if focusedTile - Self.columns >= 0 { focusedTile -= Self.columns }
        case .down: if focusedTile + Self.columns < tiles.count { focusedTile += Self.columns }
        case .left: focusedTile = max(0, focusedTile - 1)
        case .right: focusedTile = min(tiles.count - 1, focusedTile + 1)
        case .select: activity = "Opened \(tiles[focusedTile]) in the demo."
        case .home:
            focusedTile = 0
            activity = "Demo home screen."
        case .back: activity = "Returned to the demo home screen."
        case .volumeUp: volume = min(100, volume + 1)
        case .volumeDown: volume = max(0, volume - 1)
        case .mute: isMuted.toggle()
        case .play:
            isPlaying = true
            activity = "Demo playback started."
        case .pause:
            isPlaying = false
            activity = "Demo playback paused."
        case .rewind: activity = "Demo playback rewound."
        case .fastForward: activity = "Demo playback advanced."
        case .inputSource: activity = "Demo input chooser opened."
        case .channelUp: activity = "Demo channel advanced."
        case .channelDown: activity = "Demo channel moved back."
        case .guide: activity = "Demo guide opened."
        case .digit0, .digit1, .digit2, .digit3, .digit4, .digit5, .digit6, .digit7, .digit8, .digit9:
            activity = "Demo number key selected."
        case .powerOn: break
        }
    }

    /// Only a character count survives the call; entered demo text is not retained.
    func sendText(_ input: RemoteTextInput) {
        guard isPoweredOn else { return }
        textCharacterCount = input.value.count
        activity = "Demo received \(textCharacterCount) characters. No text was sent to a TV."
    }
}
