#if os(iOS)
import SwiftUI

struct TouchPadLegend: View {
    enum Style {
        /// Fits on the pad itself as the first-run coach.
        case compact
        /// The settings sheet.
        case full
    }

    struct Row: Identifiable {
        let systemImage: String
        let gesture: String
        let action: String
        var id: String { gesture + action }
    }

    struct GestureGroup: Identifiable {
        let title: String
        let rows: [Row]
        var id: String { title }
    }

    var style: Style = .full
    var kind: DeviceKind = .roku

    static func groups(for kind: DeviceKind) -> [GestureGroup] {
        switch kind {
        case .appleTV: [appleTVOneFinger, leftEdge, backButton]
        default: [rokuOneFinger, rokuTwoFingers, leftEdge, backButton]
        }
    }

    /// The Apple TV follows the finger itself, so resting does not repeat and
    /// a second finger is ignored.
    private static var appleTVOneFinger: GestureGroup {
        GestureGroup(
            title: String(localized: "One finger", comment: "Touch pad legend heading for one-finger gestures"),
            rows: [
                Row(
                    systemImage: "hand.draw",
                    gesture: String(localized: "Swipe", comment: "Touch pad legend gesture"),
                    action: String(localized: "Move", comment: "Touch pad legend action for swiping")),
                Row(
                    systemImage: "hand.tap",
                    gesture: String(localized: "Tap", comment: "Touch pad legend gesture"),
                    action: RemoteButton.select.description),
                Row(
                    systemImage: "ellipsis.circle",
                    gesture: String(localized: "Hold", comment: "Touch pad legend gesture"),
                    action: String(localized: "Options", comment: "Touch pad legend action for a two-finger hold")),
            ])
    }

    private static var rokuOneFinger: GestureGroup {
            GestureGroup(
                title: String(localized: "One finger", comment: "Touch pad legend heading for one-finger gestures"),
                rows: [
                    Row(
                        systemImage: "hand.draw",
                        gesture: String(localized: "Swipe", comment: "Touch pad legend gesture"),
                        action: String(localized: "Move", comment: "Touch pad legend action for swiping")),
                    Row(
                        systemImage: "hand.raised",
                        gesture: String(localized: "Swipe and rest", comment: "Touch pad legend gesture"),
                        action: String(
                            localized: "Repeat, or scan video",
                            comment: "Touch pad legend action for swiping and then holding still")),
                    Row(
                        systemImage: "hand.tap",
                        gesture: String(localized: "Tap", comment: "Touch pad legend gesture"),
                        action: String(localized: "OK", comment: "Touch pad legend action for tapping")),
                    Row(
                        systemImage: "playpause",
                        gesture: String(localized: "Hold", comment: "Touch pad legend gesture"),
                        action: String(
                            localized: "Play or pause", comment: "Touch pad legend action for a one-finger hold")),
                ])
    }

    private static var rokuTwoFingers: GestureGroup {
            GestureGroup(
                title: String(localized: "Two fingers", comment: "Touch pad legend heading for two-finger gestures"),
                rows: [
                    Row(
                        systemImage: "speaker.slash",
                        gesture: String(localized: "Tap", comment: "Touch pad legend gesture"),
                        action: String(localized: "Mute", comment: "Touch pad legend action for a two-finger tap")),
                    Row(
                        systemImage: "asterisk",
                        gesture: String(localized: "Hold", comment: "Touch pad legend gesture"),
                        action: String(localized: "Options", comment: "Touch pad legend action for a two-finger hold")),
                    Row(
                        systemImage: "arrow.left.and.right",
                        gesture: String(localized: "Sideways", comment: "Touch pad legend gesture"),
                        action: String(
                            localized: "Rewind or fast forward",
                            comment: "Touch pad legend action for a two-finger sideways swipe")),
                    Row(
                        systemImage: "arrow.up.and.down",
                        gesture: String(localized: "Up and down", comment: "Touch pad legend gesture"),
                        action: String(
                            localized: "Volume", comment: "Touch pad legend action for a two-finger vertical drag")),
                ])
    }

    private static var leftEdge: GestureGroup {
            GestureGroup(
                title: String(localized: "Left edge", comment: "Touch pad legend heading for the volume strip along the left edge"),
                rows: [
                    Row(
                        systemImage: "speaker.wave.2",
                        gesture: String(localized: "Slide", comment: "Touch pad legend gesture"),
                        action: String(
                            localized: "Volume up or down", comment: "Touch pad legend action for sliding the rail")),
                    Row(
                        systemImage: "speaker.slash",
                        gesture: String(localized: "Tap", comment: "Touch pad legend gesture"),
                        action: String(
                            localized: "Show it, then louder, mute or quieter",
                            comment: "Touch pad legend action for tapping the volume strip: the first tap shows it, later taps on its top, middle or bottom act")),
                    Row(
                        systemImage: "timer",
                        gesture: String(localized: "Hold", comment: "Touch pad legend gesture"),
                        action: String(
                            localized: "Repeat, or mute for a set time",
                            comment: "Touch pad legend action for holding the rail")),
                ])
    }

    private static var backButton: GestureGroup {
            GestureGroup(
                title: String(localized: "Back button", comment: "Touch pad legend heading for the Back button"),
                rows: [
                    Row(
                        systemImage: "chevron.backward",
                        gesture: String(localized: "Tap", comment: "Touch pad legend gesture"),
                        action: RemoteButton.back.description),
                    Row(
                        systemImage: "house",
                        gesture: String(localized: "Hold", comment: "Touch pad legend gesture"),
                        action: RemoteButton.home.description),
                ])
    }

    var body: some View {
        switch style {
        case .full:
            VStack(alignment: .leading, spacing: 22) {
                ForEach(Self.groups(for: kind)) { group in
                    groupView(group, font: .body)
                }
            }
        case .compact:
            ViewThatFits(in: .vertical) {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(Self.groups(for: kind)) { group in
                        groupView(group, font: .footnote)
                    }
                }
                HStack(alignment: .top, spacing: 16) {
                    ForEach(Self.groups(for: kind)) { group in
                        groupView(group, font: .caption)
                    }
                }
                HStack(alignment: .top, spacing: 10) {
                    ForEach(Self.groups(for: kind)) { group in
                        groupView(group, font: .caption2)
                    }
                }
            }
        }
    }

    private func groupView(_ group: GestureGroup, font: Font) -> some View {
        VStack(alignment: .leading, spacing: style == .full ? 10 : 4) {
            Text(group.title)
                .font(font.weight(.semibold))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)
            ForEach(group.rows) { row in
                HStack(spacing: 8) {
                    Image(systemName: row.systemImage)
                        .frame(width: style == .full ? 28 : 20)
                        .foregroundStyle(.tint)
                    Text(row.gesture)
                        .fontWeight(.medium)
                    Text(row.action)
                        .foregroundStyle(.secondary)
                }
                .font(font)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .accessibilityElement(children: .combine)
            }
        }
    }
}

struct TouchPadLegendSheet: View {
    /// The kinds of device the user has. More than one shows a picker.
    var kinds: [DeviceKind] = [.roku]
    @State private var selected: DeviceKind?
    @Environment(\.dismiss) private var dismiss

    private var kind: DeviceKind {
        selected ?? kinds.first ?? .roku
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    if kinds.count > 1 {
                        Picker(
                            String(localized: "Device", comment: "Picker in the touch pad gesture guide that chooses which kind of device the gestures are for"),
                            selection: Binding(get: { kind }, set: { selected = $0 })
                        ) {
                            ForEach(kinds, id: \.self) { kind in
                                Text(verbatim: kind == .appleTV ? "Apple TV" : "Roku").tag(kind)
                            }
                        }
                        .pickerStyle(.segmented)
                    }
                    TouchPadLegend(style: .full, kind: kind)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
            }
            .navigationTitle(String(localized: "Touch pad gestures", comment: "Title of the touch pad gesture guide"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(String(localized: "Done", comment: "Button to dismiss the touch pad gesture guide")) {
                        dismiss()
                    }
                }
            }
        }
        .customAccentColorTint()
    }
}
#endif
