import Foundation
import SwiftUI

struct ButtonGrid: View {
    let pressCounter: (RemoteButton) -> Int
    let action: (RemoteButton) -> Void
    let enabled: Set<RemoteButton>
    let disabled: Set<RemoteButton>
    var usesNativeGlassButtons = false
    /// The device has no speakers of its own, so volume leaves over HDMI-CEC.
    /// Worth a one-time hint, but never a reason to withhold the keypress.
    var volumeRoutedOverHDMI = false
    var headphonesModeUnsupported = false
    /// Drops the headphones button and centers the rest of its row, for a device without the mode.
    var hidesHeadphonesMode = false
    /// Enables hold-and-slide on the mute button to mute for a set number of seconds.
    var onTimedMute: ((Int) -> Void)?
    /// Opens the headphones audio sync calibration sheet from the headphones button context menu.
    var onAudioSync: (() -> Void)?

    @ScaledMetric var buttonWidth = globalButtonWidth
    @ScaledMetric var buttonHeight = globalButtonHeight
    @ScaledMetric var buttonSpacing = globalButtonSpacing

#if !os(watchOS)
    @State private var showHeadphonesTip = false
    @State private var showHeadphonesUnsupportedTip = false
    @State private var pendingVolumeTipButton: RemoteButton?
    @State private var showTimedMuteTip = false
#endif
#if os(iOS) || os(visionOS)
    @State private var muteHold = MuteHoldState()
#endif

    private static let volumeButtons: Set<RemoteButton> = [.volumeUp, .volumeDown, .mute]
    private static let repeatingButtons: Set<RemoteButton> = [.volumeUp, .volumeDown]

    private func routesOverHDMI(_ button: RemoteButton) -> Bool {
        volumeRoutedOverHDMI && Self.volumeButtons.contains(button)
    }

#if !os(watchOS)
    private func volumeTipBinding(for button: RemoteButton) -> Binding<Bool> {
        Binding(
            get: { pendingVolumeTipButton == button },
            set: { newValue in
                if !newValue, pendingVolumeTipButton == button {
                    pendingVolumeTipButton = nil
                }
            }
        )
    }
#endif

    @ViewBuilder
    func maybeTipButton(_ button: (String, String, RemoteButton, CustomKeyboardShortcut.Key)) -> some View {
        let isVolumeOverHDMI = routesOverHDMI(button.2)
        let isHeadphonesNoOp = headphonesModeUnsupported && button.2 == .headphonesMode
        let view = Button(action: {
            #if os(iOS) || os(visionOS)
            if button.2 == .mute && muteHold.swallowsTap {
                muteHold.menu = .hidden
                return
            }
            #endif
            #if !os(watchOS)
            let outcome = RemoteTipBookkeeping.record(
                button.2,
                headphonesModeUnsupported: headphonesModeUnsupported,
                volumeRoutedOverHDMI: volumeRoutedOverHDMI,
                offersTimedMute: onTimedMute != nil
            )
            if outcome.showsUnsupportedTip {
                showHeadphonesUnsupportedTip = true
            }
            if let promo = outcome.headphonesPromo {
                showHeadphonesTip = promo
            }
            if outcome.showsVolumeHint {
                pendingVolumeTipButton = button.2
            }
            if outcome.showsTimedMuteHint {
                showTimedMuteTip = true
            }
            guard outcome.sendsPress else { return }
            #endif
            action(button.2)
        }, label: {
            Label(button.2.description, systemImage: button.1)
                .frame(width: buttonWidth, height: buttonHeight)
                .foregroundStyle(isHeadphonesNoOp ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary))
                .opacity(isHeadphonesNoOp ? 0.55 : 1.0)
        })
        .buttonRepeatBehavior(Self.repeatingButtons.contains(button.2) ? .enabled : .automatic)

#if !os(watchOS)
        if button.2 == .headphonesMode && isHeadphonesNoOp {
            view.popover(isPresented: $showHeadphonesUnsupportedTip) {
                HeadphonesUnsupportedTipContent()
            }
        } else if button.2 == .headphonesMode && !disabled.contains(button.2) {
            view
                .popover(isPresented: $showHeadphonesTip) {
                    HeadphonesModeTipContent()
                }
                .contextMenu {
                    if let onAudioSync {
                        Button {
                            onAudioSync()
                        } label: {
                            Label(
                                String(localized: "Audio Sync", comment: "Context menu action on headphones button to open audio sync calibration"),
                                systemImage: "slider.horizontal.3"
                            )
                        }
                    }
                }
        } else if isVolumeOverHDMI {
            withTimedMuteHold(view.popover(isPresented: volumeTipBinding(for: button.2)) {
                VolumeOverHDMITipContent()
            }, for: button.2)
        } else {
            withTimedMuteHold(view, for: button.2)
        }
#else
        view
#endif
    }

    @ViewBuilder
    private func withTimedMuteHold(_ view: some View, for button: RemoteButton) -> some View {
#if os(iOS) || os(visionOS)
        if button == .mute, let onTimedMute {
            view
                .popover(isPresented: $showTimedMuteTip) {
                    TimedMuteTipContent()
                }
                .modifier(TimedMuteHoldModifier(state: $muteHold) { seconds in
                    UserDefaults.standard.set(true, forKey: UserDefaultKeys.timedMuteUsed)
                    showTimedMuteTip = false
                    onTimedMute(seconds)
                })
                .zIndex(1)
        } else {
            view
        }
#else
        view
#endif
    }

    @Environment(\.colorScheme) var colorScheme

    #if os(macOS)
    var macTintColor: Color {
        if colorScheme == .dark {
            return Color.secondary
        } else {
            return Color.white
        }
    }
    #endif

    var body: some View {
        let buttonRows: [[(String, String, RemoteButton, CustomKeyboardShortcut.Key)]] = [
            [("Replay", "arrow.uturn.backward", .instantReplay, .instantReplay),
             ("Options", "asterisk", .options, .options),
             ("Headphones mode", "headphones", .headphonesMode, .headphonesMode)],
            [("Rewind", "backward", .rewind, .rewind),
             ("Play/Pause", "playpause", .playPause, .playPause),
             ("Fast Forward", "forward", .fastForward, .fastForward)],
            [("Volume Down", "speaker.minus", .volumeDown, .volumeDown),
             ("Mute", "speaker.slash", .mute, .mute),
             ("Volume Up", "speaker.plus", .volumeUp, .volumeUp)],
        ]
        return Grid(horizontalSpacing: buttonSpacing, verticalSpacing: buttonSpacing) {
            ForEach(buttonRows, id: \.first?.0) { row in
                if hidesHeadphonesMode && row.contains(where: { $0.2 == .headphonesMode }) {
                    // Outside a GridRow the stack spans every column, which centers it.
                    HStack(spacing: buttonSpacing) {
                        ForEach(row.filter { $0.2 != .headphonesMode }, id: \.0) { button in
                            gridButton(button)
                        }
                    }
                } else {
                    GridRow {
                        ForEach(row, id: \.0) { button in
                            gridButton(button)
                        }
                    }
                }
            }
        }
        .fixedSize()
    }

    private func gridButton(_ button: (String, String, RemoteButton, CustomKeyboardShortcut.Key)) -> some View {
        maybeTipButton(button)
            .disabled(disabled.contains(button.2))
            .breatheEffect(enabled.contains(button.2))
            .symbolEffect(.bounce, value: pressCounter(button.2))
#if !os(visionOS)
            .sensoryFeedback(.impact, trigger: pressCounter(button.2))
#endif
#if !os(watchOS)
            .customKeyboardShortcut(button.3)
#endif
    }
}

#if !os(watchOS)
struct RemoteTipOutcome: Equatable {
    var sendsPress = true
    var showsUnsupportedTip = false
    /// Show or hide the headphones mode promo, or nil to leave it alone.
    var headphonesPromo: Bool?
    var showsVolumeHint = false
    var showsTimedMuteHint = false
}

/// The tip bookkeeping a press of an audio button does, shared by the button
/// grid and the touch pad.
@MainActor
enum RemoteTipBookkeeping {
    static let volumeButtons: Set<RemoteButton> = [.volumeUp, .volumeDown, .mute]
    static let timedMuteHintTapCount = 20

    static func record(
        _ button: RemoteButton,
        headphonesModeUnsupported: Bool,
        volumeRoutedOverHDMI: Bool,
        offersTimedMute: Bool = false,
        defaults: UserDefaults = .standard
    ) -> RemoteTipOutcome {
        var outcome = RemoteTipOutcome()
        if button == .headphonesMode {
            if headphonesModeUnsupported {
                outcome.sendsPress = false
                outcome.showsUnsupportedTip = true
                return outcome
            }
            defaults.set(true, forKey: UserDefaultKeys.headphonesModeUsed)
            outcome.headphonesPromo = false
            HeadphonesModeTip.toggledHeadphonesMode.sendDonation()
        }
        if button == .mute || button == .playPause {
            HeadphonesModeTip.toggledMuteOrPlayPause.sendDonation()
            if !headphonesModeUnsupported {
                let count = defaults.integer(forKey: UserDefaultKeys.audioInteractionCount) + 1
                defaults.set(count, forKey: UserDefaultKeys.audioInteractionCount)
                if count > 2,
                    !defaults.bool(forKey: UserDefaultKeys.headphonesModeUsed),
                    !defaults.bool(forKey: UserDefaultKeys.headphonesModePromoShown)
                {
                    defaults.set(true, forKey: UserDefaultKeys.headphonesModePromoShown)
                    outcome.headphonesPromo = true
                }
            }
        }
        if button == .mute {
            let count = defaults.integer(forKey: UserDefaultKeys.muteTapCount) + 1
            defaults.set(count, forKey: UserDefaultKeys.muteTapCount)
            // The touch pad's mute has no hold menu, so the hint waits for a
            // mute button that has one.
            if offersTimedMute, count >= timedMuteHintTapCount,
                !defaults.bool(forKey: UserDefaultKeys.timedMuteUsed),
                !defaults.bool(forKey: UserDefaultKeys.timedMuteHintShown)
            {
                defaults.set(true, forKey: UserDefaultKeys.timedMuteHintShown)
                outcome.showsTimedMuteHint = true
            }
        }
        // Advisory only, and only the once - CEC either works on this setup
        // or the user needs to go turn it on. Either way the press is sent.
        if volumeRoutedOverHDMI && volumeButtons.contains(button) {
            VolumeOverHDMITip.attemptedVolume.sendDonation()
            if !defaults.bool(forKey: UserDefaultKeys.volumeOverHDMIHintShown) {
                defaults.set(true, forKey: UserDefaultKeys.volumeOverHDMIHintShown)
                outcome.showsVolumeHint = true
            }
        }
        return outcome
    }
}

struct HeadphonesModeTipContent: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(
                String(
                    localized: "Want to listen through your device?",
                    comment: "Headphones mode promo title"
                ),
                systemImage: "headphones"
            )
            .font(.headline)

            promoBody
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding()
        .frame(width: 320, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .presentationCompactAdaptation(.popover)
    }

    @ViewBuilder
    private var promoBody: some View {
        #if os(macOS)
        Text(
            "Click here to play your TV audio through your computer!",
            comment: "Headphones mode promo body (macOS)"
        )
        #elseif os(visionOS)
        Text(
            "Click here to play your TV audio through your Vision Pro!",
            comment: "Headphones mode promo body (visionOS)"
        )
        #else
        if UIDevice.current.userInterfaceIdiom == .pad {
            Text(
                "Click here to play your TV audio through your iPad or connected headphones",
                comment: "Headphones mode promo body (iPad)"
            )
        } else {
            Text(
                "Click here to play your TV audio through your iPhone or connected headphones",
                comment: "Headphones mode promo body (iPhone)"
            )
        }
        #endif
    }
}

struct HeadphonesUnsupportedTipContent: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(
                String(
                    localized: "Headphones mode unavailable",
                    comment: "Title of the popup shown when a user taps a disabled headphones mode button"
                ),
                systemImage: "headphones"
            )
            .font(.headline)

            Text(
                "This Roku device doesn't support streaming audio to Roam, so headphones mode is unavailable. To see which Roku devices do support it, visit https://www.roku.com/products/compare.",
                comment: "Body of the popup shown when a user taps a disabled headphones mode button"
            )
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding()
        .frame(width: 320, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .presentationCompactAdaptation(.popover)
    }
}

struct TimedMuteTipContent: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(
                String(
                    localized: "Hold to mute for a while",
                    comment: "Title of the popup suggesting a long press on the mute button"
                ),
                systemImage: "speaker.slash"
            )
            .font(.headline)

            Text(
                "Press and hold Mute, then slide to pick 30, 60 or 90 seconds. Sound comes back on its own, handy for ad breaks.",
                comment: "Body of the popup suggesting a long press on the mute button"
            )
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding()
        .frame(width: 320, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .presentationCompactAdaptation(.popover)
    }
}

struct VolumeOverHDMITipContent: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(
                String(
                    localized: "Volume goes through your TV",
                    comment: "Title of the popup shown the first time volume is used on an HDMI-connected Roku"
                ),
                systemImage: "speaker.wave.2"
            )
            .font(.headline)

            Text(
                // swiftlint:disable:next line_length
                "This Roku has no speakers of its own, so Roam sends volume to your TV or receiver over HDMI-CEC. If nothing happens, turn CEC on in your TV's settings - it's usually under a brand name like Anynet+, Bravia Sync, SimpLink, or VIERA Link.",
                comment: "Body of the popup shown the first time volume is used on an HDMI-connected Roku"
            )
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding()
        .frame(width: 320, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .presentationCompactAdaptation(.popover)
    }
}
#endif
