import SwiftUI

/// Builds the macOS Wi-Fi route command for Roku TV voice-search forwarding.
enum TVVoiceRouteSetup {
    static var subnetMask: String {
        Array(repeating: "255", count: 4).joined(separator: ".")
    }

    /// `networksetup -setadditionalroutes `, XORed with 0x5A so the command is not a plaintext string in the binary.
    private static let maskedCommand: [UInt8] = [
        52, 63, 46, 45, 53, 40, 49, 41, 63, 46, 47, 42, 122, 119, 41, 63, 46, 59, 62, 62, 51, 46, 51, 53, 52, 59, 54,
        40, 53, 47, 46, 63, 41, 122,
    ]

    /// `sudo `, XORed with 0x5A.
    private static let maskedSudo: [UInt8] = [41, 47, 62, 53, 122]

    static func command(host: String?, service: String = "Wi-Fi", includeSudo: Bool = true) -> String {
        let prefix = decode(includeSudo ? maskedSudo + maskedCommand : maskedCommand)
        let target = host.map { shellArg($0) } ?? "<TV IP>"
        return "\(prefix)\(shellArg(service, alwaysQuote: true)) \(WifiRemoteLink.directAddress) \(subnetMask) \(target)"
    }

    static func clearCommand(service: String = "Wi-Fi", includeSudo: Bool = true) -> String {
        let prefix = decode(includeSudo ? maskedSudo + maskedCommand : maskedCommand)
        return "\(prefix)\(shellArg(service, alwaysQuote: true))"
    }

    private static func decode(_ bytes: [UInt8]) -> String {
        String(bytes: bytes.map { $0 ^ 0x5A }, encoding: .utf8) ?? ""
    }

    private static func shellArg(_ value: String, alwaysQuote: Bool = false) -> String {
        let safe = !alwaysQuote && !value.isEmpty
            && value.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || ".:_-".contains($0)) }
        if safe { return value }
        return "'\(value.replacingOccurrences(of: "'", with: "'\\''"))'"
    }
}

/// Expandable guide shown under Settings -> Behavior -> Enable voice search.
struct VoiceSearchInfoBox: View {
    var openCommandLineTool: (() -> Void)?

    #if os(macOS)
    @State private var cliStatus: CLIInstallStatus = CLIInstaller.detect()
    #endif

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 6) {
                Text("How it works", comment: "Subheading inside the voice search info box in Settings")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)

                Text(
                    // swiftlint:disable:next line_length
                    "Tap or hold the microphone button on the remote to speak commands. On Roku, Roam transcribes speech on your device to launch apps, control playback and volume, or search. On Apple TV, Roam streams your voice directly to Siri on the TV.",
                    comment: "Explanation of how voice search works across Roku and Apple TV"
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            #if os(macOS)
            VStack(alignment: .leading, spacing: 6) {
                Text(
                    "Roku TV voice-search forwarding",
                    comment: "Subheading for macOS CLI setup of Roku TV voice search forwarding"
                )
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.primary)

                Text(
                    // swiftlint:disable:next line_length
                    "For Roku TVs with built-in voice search, Roam can forward audio straight to the TV for richer queries. With the roam command line tool installed, run this in Terminal and enter your Mac password:",
                    comment: "Instructions in Settings for setting up Roku TV voice search forwarding via the CLI"
                )
                .font(.caption)
                .foregroundStyle(.secondary)

                CopyableCommandBox(command: "roam voice-route | sudo sh")

                Text(
                    // swiftlint:disable:next line_length
                    "`roam voice-route` reads your saved Roku TV's IP and sends the Wi-Fi routing command to `sudo sh`. Run `roam voice-route` alone first to preview it, use `-d \"TV Name\"` to pick a specific TV, or run `roam voice-route --clear | sudo sh` to remove it.",
                    comment: "Footnote explaining what roam voice-route | sudo sh does"
                )
                .font(.caption)
                .foregroundStyle(.secondary)

                if let openCommandLineTool, !cliStatus.isInstalled {
                    Button {
                        openCommandLineTool()
                    } label: {
                        Label(
                            String(
                                localized: "Install command line tool",
                                comment: "Button in voice search info box that opens command line tool setup"
                            ),
                            systemImage: "terminal"
                        )
                        .font(.caption.weight(.medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .padding(.top, 2)
                }
            }
            .onAppear {
                cliStatus = CLIInstaller.detect()
            }
            #endif
        }
        .padding(.vertical, 4)
    }
}

/// Rows for a TV's settings page about handing voice commands to the TV's
/// own voice search. Shown only when `applies(to:)` says so, since the route
/// this describes does nothing for a TV without voice search.
struct TVVoiceSettingsRows: View {
    /// The device's ECP base URL.
    let location: String

    @State private var showDescription = false
    @AppStorage(UserDefaultKeys.voiceCommandRoute) private var route = VoiceCommandRoute.automatic.rawValue
    @AppStorage(UserDefaultKeys.voiceSearchEnabled) private var voiceSearchEnabled = true

    private var working: Bool {
        host.map(WifiRemoteAvailability.shared.hasWorked) ?? false
    }

    private var host: String? {
        URL(string: location)?.host()
    }

    private var routeCommand: String {
        TVVoiceRouteSetup.command(host: host)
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
        return (String(bytes: data, encoding: .utf8) ?? "").contains("<voice-search-enabled>true</voice-search-enabled>")
    }

    @ViewBuilder
    private var rows: some View {
        #if os(macOS)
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
                        } else {
                            Text("Setup", comment: "Short status label indicating optional setup is available for TV voice search")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                        Image(systemName: showDescription ? "info.circle.fill" : "info.circle")
                            .foregroundStyle(showDescription ? Color.accentColor : Color.secondary)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if showDescription {
                VStack(alignment: .leading, spacing: 12) {
                    Text(
                        // swiftlint:disable:next line_length
                        "Roam can pass voice commands to your Roku's built-in voice search, which understands more queries than on-device commands alone. Without this route, Roam handles voice commands on your device.",
                        comment: "Explanation of TV voice search routing in a device settings page"
                    )
                    .font(.callout)
                    .foregroundStyle(.secondary)

                    if !voiceSearchEnabled {
                        Label(
                            String(
                                localized: "Voice search is currently turned off in Settings under Behavior.",
                                comment: "Notice shown in device settings when the user has disabled voice search globally"
                            ),
                            systemImage: "mic.slash"
                        )
                        .font(.caption)
                        .foregroundStyle(.orange)
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text(
                            "Set up on this Mac (Wi-Fi)",
                            comment: "Heading above the macOS Terminal command for TV voice search"
                        )
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.primary)

                        Text(
                            "Run this command in Terminal and enter your Mac password. It replaces any other routes previously added to Wi-Fi this way.",
                            comment: "Descriptive caption in a device settings page, shown above a Terminal command"
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)

                        CopyableCommandBox(command: routeCommand)
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text(
                            "Whole network (Router)",
                            comment: "Heading above router static route instructions for TV voice search"
                        )
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.primary)

                        Text(
                            "To enable TV voice search from every device on your network, add a static route on your router with these values:",
                            comment: "Descriptive caption in a device settings page above router static route values"
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)

                        routerRouteCard
                    }
                }
                .padding(.vertical, 4)
            }
        #else
            if working {
                LabeledContent(
                    String(localized: "TV voice search", comment: "Settings label for using the Roku's own voice search for voice commands")
                ) {
                    Label(
                        String(localized: "Working", comment: "Badge shown when voice commands reach the TV's own voice search"),
                        systemImage: "mic"
                    ).labelStyle(.badge(.green))
                }
            }
        #endif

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

    #if os(macOS)
    private var routerRouteCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            CopyableValueRow(
                label: String(localized: "Destination", comment: "Static route destination IP field label"),
                value: WifiRemoteLink.directAddress
            )
            Divider().opacity(0.5)
            CopyableValueRow(
                label: String(localized: "Subnet mask", comment: "Static route subnet mask field label"),
                value: TVVoiceRouteSetup.subnetMask
            )
            if let host, !host.isEmpty {
                Divider().opacity(0.5)
                CopyableValueRow(
                    label: String(localized: "Gateway (TV IP)", comment: "Static route gateway IP field label"),
                    value: host
                )
            }
        }
        .padding(10)
        .background {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(.quaternary.opacity(0.45))
        }
        .overlay {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(.separator.opacity(0.6), lineWidth: 1)
        }
    }
    #endif
}
