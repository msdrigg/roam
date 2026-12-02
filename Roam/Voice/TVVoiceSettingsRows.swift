import SwiftUI

/// Rows for a TV's settings page about handing voice commands to the TV's
/// own voice search. Shown only when `applies(to:)` says so, since the route
/// this describes does nothing for a TV without voice search.
struct TVVoiceSettingsRows: View {
    /// The device's ECP base URL.
    let location: String

    @State private var showDescription = false
    @State private var copied = false
    @AppStorage(UserDefaultKeys.voiceCommandRoute) private var route = VoiceCommandRoute.automatic.rawValue

    private var working: Bool {
        host.map(WifiRemoteAvailability.shared.hasWorked) ?? false
    }

    private var host: String? {
        URL(string: location)?.host()
    }

    /// `sudo networksetup -setadditionalroutes "Wi-Fi" `, each byte XORed with
    /// 0x5A so the command is not a string in the binary.
    private static let maskedCommand: [UInt8] = [
        41, 47, 62, 53, 122, 52, 63, 46, 45, 53, 40, 49, 41, 63, 46, 47, 42, 122, 119, 41, 63, 46, 59, 62, 62, 51, 46,
        51, 53, 52, 59, 54, 40, 53, 47, 46, 63, 41, 122, 120, 13, 51, 119, 28, 51, 120, 122,
    ]

    private var routeCommand: String {
        let command = String(decoding: Self.maskedCommand.map { $0 ^ 0x5A }, as: UTF8.self)
        let mask = Array(repeating: "255", count: 4).joined(separator: ".")
        return "\(command)\(WifiRemoteLink.directAddress) \(mask) \(host ?? "<TV IP>")"
    }

    var body: some View {
        if #available(iOS 27.0, macOS 27.0, visionOS 27.0, *) {
            rows
        }
    }

    /// Whether to show these rows for a TV. The page asks before adding the
    /// view, since a view with no rows would never run its own task.
    static func applies(to location: String) async -> Bool {
        if let host = URL(string: location)?.host(), WifiRemoteAvailability.shared.hasWorked(host) { return true }
        guard let url = URL(string: "\(location)query/device-info") else { return false }
        var request = URLRequest(url: url)
        request.timeoutInterval = 1.5
        guard let (data, _) = try? await URLSession.shared.data(for: request) else { return false }
        return String(decoding: data, as: UTF8.self).contains("<voice-search-enabled>true</voice-search-enabled>")
    }

    @ViewBuilder
    private var rows: some View {
        Button {
            withAnimation { showDescription.toggle() }
        } label: {
            LabeledContent(
                String(localized: "TV voice search", comment: "Settings label for using the Roku's own voice search for voice commands")
            ) {
                HStack(spacing: 8) {
                    if working {
                        Label(
                            String(localized: "Working", comment: "Badge shown when voice commands reach the TV's own voice search"),
                            systemImage: "mic"
                        ).labelStyle(.badge(.green))
                    }
                    Image(systemName: "info.circle")
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)

        if showDescription {
            VStack(alignment: .leading, spacing: 6) {
                Text(
                    // swiftlint:disable:next line_length
                    "Roam can pass voice commands to your Roku's own voice search, which understands more than Roam does by itself. This needs your network to route the address \(WifiRemoteLink.directAddress) to this TV. Without that, Roam handles voice commands itself.",
                    comment: "Descriptive caption in a device settings page. The placeholder is an IP address."
                )
                #if os(macOS)
                    Text(
                        "To set it up for this Mac on Wi-Fi, run this in Terminal. It replaces any other routes you added to Wi-Fi this way.",
                        comment: "Descriptive caption in a device settings page, shown above a Terminal command"
                    )
                    HStack(alignment: .top, spacing: 8) {
                        Text(verbatim: routeCommand)
                            .font(.caption.monospaced())
                            .foregroundStyle(.primary)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(routeCommand, forType: .string)
                            copied = true
                        } label: {
                            Label(
                                String(localized: "Copy", comment: "Button that copies a Terminal command"),
                                systemImage: copied ? "checkmark" : "doc.on.doc"
                            )
                            .labelStyle(.iconOnly)
                        }
                        .buttonStyle(.borderless)
                    }
                    .padding(8)
                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
                    .task(id: copied) {
                        guard copied else { return }
                        try? await Task.sleep(for: .seconds(2))
                        copied = false
                    }
                    Text(
                        "A static route on your router does the same for every device on the network.",
                        comment: "Descriptive caption in a device settings page"
                    )
                #else
                    Text(
                        // swiftlint:disable:next line_length
                        "To set it up, add a static route on your router that sends \(WifiRemoteLink.directAddress) to this TV's IP address (\(host ?? "")).",
                        comment: "Descriptive caption in a device settings page. The placeholders are IP addresses."
                    )
                #endif
            }
            .foregroundStyle(.secondary)
            .font(.caption)
        }

        #if DEBUG
            Picker(selection: $route) {
                Text(verbatim: "Automatic").tag(VoiceCommandRoute.automatic.rawValue)
                Text(verbatim: "TV only").tag(VoiceCommandRoute.tv.rawValue)
                Text(verbatim: "On-device only").tag(VoiceCommandRoute.onDevice.rawValue)
            } label: {
                Text(verbatim: "Voice route (debug)")
            }
        #endif
    }
}
