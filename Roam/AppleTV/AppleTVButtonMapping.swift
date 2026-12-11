import Foundation
import RoamAppleTV

struct AppleTVKeyPress: Equatable, Sendable {
    let button: AppleTVButton
    let action: AppleTVPressAction

    init(_ button: AppleTVButton, _ action: AppleTVPressAction = .tap) {
        self.button = button
        self.action = action
    }
}

extension RemoteButton {
    /// The Siri Remote press that stands in for this Roku key. `power` is
    /// absent because it needs the TV's power state, and Roku-only keys such
    /// as inputs, channels and Find Remote have no equivalent.
    var appleTVKeyPress: AppleTVKeyPress? {
        switch self {
        case .up: AppleTVKeyPress(.up)
        case .down: AppleTVKeyPress(.down)
        case .left: AppleTVKeyPress(.left)
        case .right: AppleTVKeyPress(.right)
        case .select, .enter: AppleTVKeyPress(.select)
        // The TV button opens the Apple TV app unless the TV is set otherwise;
        // holding Back goes to the Home Screen either way.
        case .home: AppleTVKeyPress(.menu, .hold)
        case .back, .backspace: AppleTVKeyPress(.menu)
        // A long press on the touch surface opens the context menu, the
        // closest thing tvOS has to Roku's options key.
        case .options: AppleTVKeyPress(.select, .hold)
        case .playPause: AppleTVKeyPress(.playPause)
        case .rewind, .instantReplay: AppleTVKeyPress(.skipBackward)
        case .fastForward: AppleTVKeyPress(.skipForward)
        case .volumeUp: AppleTVKeyPress(.volumeUp)
        case .volumeDown: AppleTVKeyPress(.volumeDown)
        case .mute: AppleTVKeyPress(.mute)
        case .powerOn: AppleTVKeyPress(.wake)
        case .powerOff: AppleTVKeyPress(.sleep)
        case .power, .findRemote, .search, .channelUp, .channelDown, .inputTuner, .inputHDMI1, .inputHDMI2,
            .inputHDMI3, .inputHDMI4, .inputAV1, .headphonesMode:
            nil
        }
    }

    /// Buttons with no Apple TV meaning, hidden or disabled when one is selected.
    static let rokuOnly: Set<RemoteButton> = [
        .findRemote, .search, .channelUp, .channelDown, .inputTuner, .inputHDMI1, .inputHDMI2, .inputHDMI3,
        .inputHDMI4, .inputAV1, .headphonesMode,
    ]
}
