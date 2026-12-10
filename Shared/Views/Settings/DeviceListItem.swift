import SwiftUI

struct DeviceListItem: View {
    let device: Device
    var idx: Int

#if os(watchOS)
    @EnvironmentObject private var appDelegate: RoamWatchAppDelegate
#else
    @EnvironmentObject private var appDelegate: RoamAppDelegate
#endif

    @State private var deviceError: Error?

    var body: some View {
        NavigationLink(value: NavigationDestination.deviceSettingsDestination(device.id)) {
            HStack(alignment: .center) {
                #if !os(watchOS)
                VStack(alignment: .center) {
                    FallibleImage(from: device.iconURL, fallback: device.fallbackSystemImage, maxSize: 120)
                        .frame(maxWidth: 120, maxHeight: 60)
                        .padding(.trailing, 12)
                }
                #endif

                VStack(alignment: .leading) {
                    HStack(alignment: .center, spacing: 8) {
                        DevicePresenceIndicator(presence: DeviceLivenessMonitor.shared.presence(device), size: circleSize)
                        Text(device.name)
                        #if os(watchOS)
                            .lineLimit(2)
                        #else
                            .lineLimit(1)
                        #endif
                    }
                    HStack(
                        alignment: .bottom,
                        spacing: 12,
                    ) {
                        Text(DeviceLivenessMonitor.shared.presence(device).statusText ?? getHostPortDisplay(from: device.location))
                            .foregroundStyle(Color.secondary).lineLimit(1)
#if !os(watchOS)
                        if device.supportsDatagram == true {
                            Label(String(localized: "Supported", comment: "Label indicating headphones mode is supported"), systemImage: "headphones").labelStyle(.badge(.green, iconOnly: true))
                        } else if device.supportsDatagram == false {
                            // swiftlint:disable:next line_length
                            Label(String(localized: "Not Supported", comment: "Label indicating headphones mode is not supported"), systemImage: "headphones.slash").labelStyle(.badge(.red, iconOnly: true))
                        } else {
                            // swiftlint:disable:next line_length
                            Label(String(localized: "Support Unknown", comment: "Label indicating headphones mode support is possible but not indicated"), systemImage: "headphones").labelStyle(.badge(.yellow, iconOnly: true))
                        }
                        if device.supportsAudioSettings == false {
                            Label(
                                String(
                                    localized: "No volume controls",
                                    comment: "Badge shown when a Roku device cannot accept volume commands from Roam"
                                ),
                                systemImage: "speaker.slash"
                            ).labelStyle(.badge(.red, iconOnly: true))
                        }
#endif
                    }
                }
            }
        }
        .accessibilityIdentifier("DeviceItem_\(idx)")
#if !os(watchOS)
        .contextMenu {
            Button(role: .destructive) {
                let pid = device.id
                Task {
                    do {
                        try await RoamDataHandler.shared.deleteDevice(id: pid)
                        Log.userInteraction
                            .notice(
                                "Deleted device with id \(String(describing: pid), privacy: .public)"
                            )
                    } catch {
                        Log.userInteraction.error("Error deleting device \(error, privacy: .public)")
                        deviceError = error
                    }
                }
            } label: {
                Label(String(localized: "Delete", comment: "Label on a button to delete a device"), systemImage: "trash")
            }
            NavigationLink(value: NavigationDestination.deviceSettingsDestination(device.id)) {
                Label(String(localized: "Edit", comment: "Label on a button to edit a device"), systemImage: "pencil")
            }
        }
#endif
        .alertingError(message: String(localized: "Failed to Delete Device", comment: "Alert title when deleting a device fails"), error: $deviceError)
    }
}

#if DEBUG
#Preview(
    "Device List Item",
    traits: .fixedLayout(width: 800, height: 700)
) {
    Form {
        DeviceListItem(device: getTestingDevices()[0], idx: 0)
            .padding()
    }
    .formStyle(.grouped)
}
#endif
