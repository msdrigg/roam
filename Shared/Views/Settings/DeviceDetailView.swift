import SwiftUI

struct DeviceDetailView: View {
    @Environment(\.scenePhase) private var scenePhase
    @State private var scanningActor: DeviceDiscoveryActor!

    let deviceId: String
    @State var deviceName: String = getGlobalNewDeviceName()
    @State var deviceIP: String = "192.168.0.1"
    @State var hidden: Bool = false

    @State var showHeadphonesModeDescription: Bool = false
    @State var showNoVolumeControlsDescription: Bool = false
    @State private var deviceError: Error?
    @State private var errorMessage: String = ""
    @State private var showDeleteConfirmation = false
    @State private var showTVVoiceRows = false
    #if !os(watchOS)
        @State private var showAudioSyncSheet = false
        @State private var audioSyncOffsetMs = 0
    #endif

    @State private var deviceLoader: DeviceLoader
    @State private var lastSyncedFormSignature: String?
    private enum Field: Hashable { case name, address }
    @FocusState private var editing: Field?

    @MainActor
    init(deviceId: String, dismiss: @escaping () -> Void) {
        self.dismiss = dismiss
        self.deviceId = deviceId
        self._deviceLoader = State(
            initialValue: DeviceLoader(deviceId: deviceId, dataHandler: .shared))
        #if DEBUG
        if let device = PreviewSnapshot.current?.devices.first(where: { $0.id == deviceId }) {
            _deviceName = State(initialValue: device.name)
            _deviceIP = State(initialValue: getHostPortDisplay(from: device.location))
        }
        #endif
    }

    var device: Device? {
        deviceLoader.device
    }

    var dismiss: () -> Void

    var nameValidation: String? {
        if deviceName == "" {
            "Please enter a name for your device"
        } else {
            nil
        }
    }
    var isAppleTV: Bool {
        device?.isAppleTV ?? false
    }

    var addressValidation: String? {
        if !isAppleTV && deviceIP == "" {
            "Please enter your device's IP. You can find this in your TV's Network settings"
        } else {
            nil
        }
    }

    var currentFormSignature: String {
        formSignature(deviceName: deviceName, deviceIP: deviceIP, hidden: hidden)
    }

    var body: some View {
        if runningInPreview {
            bodyContent
        } else {
            bodyContent
                .onChange(of: device?.name) { _, new in
                    // An older autosave can replace the editor's text underneath UIKit's undo ranges.
                    if let new, editing != .name {
                        deviceName = new
                        lastSyncedFormSignature = currentFormSignature
                    }
                }
                .onChange(of: device?.location) { _, new in
                    if let new, editing != .address {
                        let host = getHostPortDisplay(from: new)
                        Log.userInteraction.notice(
                            "Seeing host \(host, privacy: .public) in change")
                        deviceIP = host
                        lastSyncedFormSignature = currentFormSignature
                    }
                }
                .onChange(of: device?.hiddenAt) { _, newHiddenAt in
                    hidden = newHiddenAt != nil
                    lastSyncedFormSignature = currentFormSignature
                }
                .onAppear {
                    scanningActor = DeviceDiscoveryActor()

                    deviceName = device?.name ?? getGlobalNewDeviceName()
                    let deviceUrl = device?.location ?? "192.168.0.1"
                    let host = getHostPortDisplay(from: deviceUrl)

                    Log.userInteraction.notice("Seeing host \(host, privacy: .public)")
                    deviceIP = host
                    hidden = device?.hiddenAt != nil
                    #if !os(watchOS)
                        audioSyncOffsetMs = AudioSyncPreferences.offsetMs(for: deviceId)
                    #endif
                    lastSyncedFormSignature = currentFormSignature
                }
                .onDisappear {
                    if addressValidation != nil || nameValidation != nil {
                        return
                    }
                }
        }
    }

    @ViewBuilder
    var bodyContent: some View {
        Form {
            Section {
                EmptyView()
            } footer: {
                deviceHeader
            }
            Section(
                String(
                    localized: "Parameters",
                    comment: "Settings section title indicating device parameters")
            ) {
                VStack(alignment: .leading, spacing: 4) {
                    TextField(
                        String(
                            localized: "Name", comment: "Settings field label for the device name"),
                        text: $deviceName
                    )
                    .focused($editing, equals: .name)
                    .frame(maxWidth: .infinity)
                    if let nameValidation {
                        Text(nameValidation)
                            .foregroundStyle(.red)
                            .font(.caption)
                    }
                }
                if let device, device.isAppleTV {
                    appleTVInfoRows(device)
                } else {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            TextField(
                                String(
                                    localized: "IP Address",
                                    comment: "Settings field label for the device's IP address"),
                                text: $deviceIP
                            )
                            .focused($editing, equals: .address)
                            .frame(maxWidth: .infinity)
                            #if os(watchOS)
                                .textContentType(.URL)
                            #elseif !os(macOS)
                                .keyboardType(.numbersAndPunctuation)
                            #endif
                            #if !os(watchOS)
                                Spacer()
                                    .frame(maxWidth: 10)

                                Link(
                                    destination: URL(
                                        string: String(
                                            localized: "https://scottdriggers.com/roam/manually-add-tv/"))!
                                ) {
                                    Label("Info", systemImage: "info.circle")
                                        .labelStyle(.iconOnly)
                                }
                                .foregroundStyle(Color.secondary)
                            #endif
                        }

                        if let addressValidation {
                            Text(addressValidation)
                                .foregroundStyle(.red)
                                .font(.caption)
                        }
                    }
                }
            }

            #if !os(watchOS)
                if !isAppleTV {
                    Section(
                        String(localized: "Capabilities", comment: "Settings section label for device ")
                    ) {
                        Button(
                            action: {
                                withAnimation {
                                    showHeadphonesModeDescription = !showHeadphonesModeDescription
                                }
                            },
                            label: {
                                LabeledContent(
                                    String(
                                        localized: "Headphones mode",
                                        comment: "Settings label for headphones mode support")
                                ) {
                                    HStack(spacing: 8) {
                                        if device?.supportsDatagram == true {
                                            Label(
                                                String(
                                                    localized: "Supported",
                                                    comment:
                                                        "Label indicating headphones mode is supported"),
                                                systemImage: "headphones"
                                            ).labelStyle(.badge(.green))
                                        } else if device?.supportsDatagram == false {
                                            Label(
                                                String(
                                                    localized: "No headphones mode",
                                                    comment:
                                                        "Label indicating headphones mode is not supported"
                                                ), systemImage: "headphones.slash"
                                            ).labelStyle(.badge(.red))
                                        } else {
                                            Label(
                                                String(
                                                    localized: "Support Unknown",
                                                    comment:
                                                        "Label indicating headphones mode support is possible but not indicated"
                                                ), systemImage: "headphones"
                                            ).labelStyle(.badge(.yellow))
                                        }

                                        Image(systemName: "info.circle")
                                    }
                                }
                                .contentShape(Rectangle())
                            }
                        )
                        .buttonStyle(.plain)

                        if showHeadphonesModeDescription {
                            if device?.supportsDatagram == true {
                                Text(
                                    "Your Roku device supports streaming audio directly to Roam. Click the headphones button in the main view to see it in action!",
                                    comment: "Descriptive caption in a device settings page"
                                )
                                .foregroundStyle(.secondary)
                                .font(.caption)
                            } else if device?.supportsDatagram == false {
                                Text(
                                    // swiftlint:disable:next line_length
                                    "Some Roku devices support streaming audio directly to Roam. Unfortunately yours does not support this. To see which devices support this check out https://www.roku.com/products/compare",
                                    comment: "Descriptive caption in a device settings page"
                                )
                                .foregroundStyle(.secondary)
                                .font(.caption)
                            } else {
                                Text(
                                    // swiftlint:disable:next line_length
                                    "Some Roku devices support streaming audio directly to Roam. Roam hasn't been able to check for support on this device. Click the headphones button in the main view to see if it works for you or visit https://www.roku.com/products/compare to see which devices do support this feature.",
                                    comment: "Descriptive caption in a device settings page"
                                )
                                .foregroundStyle(.secondary)
                                .font(.caption)
                            }
                        }

                        Button {
                            showAudioSyncSheet = true
                        } label: {
                            LabeledContent(
                                String(localized: "Headphones Audio Sync", comment: "Settings row in device detail to calibrate headphones audio delay")
                            ) {
                                HStack(spacing: 6) {
                                    Text(audioSyncOffsetMs == 0 ? String(localized: "Default", comment: "Default audio sync offset label") : (audioSyncOffsetMs > 0 ? "+\(audioSyncOffsetMs) ms" : "\(audioSyncOffsetMs) ms"))
                                        .foregroundStyle(.secondary)
                                        .monospacedDigit()
                                    Image(systemName: "chevron.right")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.tertiary)
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .sheet(
                            isPresented: $showAudioSyncSheet,
                            onDismiss: {
                                audioSyncOffsetMs = AudioSyncPreferences.offsetMs(for: deviceId)
                            },
                            content: {
                                AudioSyncSheet(
                                    deviceId: deviceId,
                                    deviceName: deviceName,
                                    device: device
                                )
                            }
                        )

                        if device?.supportsAudioSettings == false {
                            Button(
                                action: {
                                    withAnimation {
                                        showNoVolumeControlsDescription = !showNoVolumeControlsDescription
                                    }
                                },
                                label: {
                                    LabeledContent(
                                        String(
                                            localized: "Volume controls",
                                            comment: "Settings label indicating whether the Roku device accepts volume commands")
                                    ) {
                                        HStack(spacing: 8) {
                                            Label(
                                                String(
                                                    localized: "No volume controls",
                                                    comment: "Badge shown when a Roku device cannot accept volume commands from Roam"
                                                ),
                                                systemImage: "speaker.slash"
                                            ).labelStyle(.badge(.red))

                                            Image(systemName: "info.circle")
                                        }
                                    }
                                    .contentShape(Rectangle())
                                }
                            )
                            .buttonStyle(.plain)

                            if showNoVolumeControlsDescription {
                                Text(
                                    // swiftlint:disable:next line_length
                                    "Roku sticks, Roku Express, and other HDMI-connected players route audio through your TV or receiver over HDMI, so Roam can't change their volume. Use your TV or receiver remote to adjust volume instead.",
                                    comment: "Descriptive caption explaining why volume controls are unavailable on HDMI-connected Roku devices"
                                )
                                .foregroundStyle(.secondary)
                                .font(.caption)
                            }
                        }

                        if let device, device.canFindRemote {
                            FindRemoteRow(device: device)
                        }

                        if let device, showTVVoiceRows {
                            TVVoiceSettingsRows(location: device.location)
                        }
                    }
                }
            #endif
            #if !os(watchOS)
                Toggle(
                    "Hide Device",
                    isOn: $hidden
                )
            #endif

            Button(
                role: .destructive,
                action: { showDeleteConfirmation = true },
                label: {
                    if isAppleTV {
                        Text("Unpair Apple TV", comment: "Text on a button that deletes an Apple TV and its pairing keys")
                    } else {
                        Text("Delete Device", comment: "Text on a button to delete the device")
                    }
                }
            )
            .frame(maxWidth: .infinity)
            .buttonStyle(.borderless)
            .foregroundStyle(Color.red)
        }
        .alert(deleteConfirmationTitle, isPresented: $showDeleteConfirmation) {
            Button(
                String(localized: "Delete", comment: "Confirm button for deleting a device"),
                role: .destructive,
                action: deleteDevice
            )
            Button(
                String(localized: "Cancel", comment: "Cancel button for the delete-device dialog"),
                role: .cancel
            ) {}
        } message: {
            if isAppleTV {
                Text(
                    "Roam will forget this Apple TV and its pairing. To use it again, add it and enter a new code.",
                    comment: "Body text of the confirmation dialog for unpairing an Apple TV"
                )
            } else {
                Text(
                    "This will remove the device from Roam. You can always add it back later.",
                    comment: "Body text of the device delete confirmation dialog"
                )
            }
        }
        .onSubmit {
            if nameValidation != nil || addressValidation != nil {
                return
            }

            Log.userInteraction.notice(
                "Saving device settings due to submit--\(deviceIP)-\(hidden)-\(deviceName)")
            save()
        }
        .onChange(of: currentFormSignature, initial: false) { _, newSignature in
            guard newSignature != lastSyncedFormSignature else {
                return
            }

            Log.userInteraction.notice("Autosaving device settings")
            save()
        }
        .formStyle(.grouped)
        #if !os(watchOS)
            .probingDeviceLiveness([deviceId], isActive: scenePhase == .active && device?.isAppleTV == false)
            .task(id: device?.location) {
                guard let location = device?.location, device?.isAppleTV == false else { return }
                showTVVoiceRows = await TVVoiceSettingsRows.applies(to: location)
            }
        #endif
        .alertingError(message: errorMessage, error: $deviceError)
    }

    private var deleteConfirmationTitle: String {
        guard let name = device?.name, !name.isEmpty else {
            return String(
                localized: "Delete device?",
                comment: "Generic title of the device delete confirmation dialog when the device name is unknown"
            )
        }
        return String(
            format: String(
                localized: "Delete “%@”?",
                comment: "Title of the device delete confirmation dialog with the device name interpolated"
            ),
            name
        )
    }

    private func deleteDevice() {
        Log.userInteraction.notice("Deleting \("device", privacy: .public)")
        let deviceId = deviceId
        Task {
            do {
                // Popping first would update the list underneath mid-animation.
                // The delete is a local database write, so the wait is short.
                try await RoamDataHandler.shared.deleteDevice(id: deviceId)

                Log.userInteraction.notice(
                    "Deleted device with id \(String(describing: deviceId), privacy: .public)"
                )
                dismiss()
            } catch {
                Log.userInteraction.error(
                    "Error deleting device \(error, privacy: .public)")
                errorMessage = String(localized: "Failed to Delete Device", comment: "Alert title when deleting a device fails")
                deviceError = error
            }
        }
    }

    @ViewBuilder
    private var deviceHeader: some View {
        #if os(macOS)
            VStack(alignment: .center, spacing: 6) {
                DeviceIconImage(device: device, maxSize: 120)
                    .frame(maxWidth: 120, maxHeight: 36, alignment: .center)

                Text(device?.name ?? getGlobalNewDeviceName())
                    .font(.title3.bold())
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
            }
            .padding(.horizontal)
            .padding(.top, 6)
            .padding(.bottom, 4)
            .frame(maxWidth: .infinity, alignment: .center)
        #else
            VStack {
                HStack(alignment: .center) {
                    DeviceIconImage(device: device, maxSize: 120)
                        #if os(watchOS)
                        .frame(maxWidth: 60, maxHeight: 36)
                        #else
                        .frame(maxWidth: 120, maxHeight: 85)
                        #endif
                        .padding(.horizontal, 12)
                        .padding(4)
                }
                .frame(maxWidth: .infinity)
                .padding(.top, 8)

                Text(device?.name ?? getGlobalNewDeviceName())
                    .font(.headline)
            }
        #endif
    }

    @ViewBuilder
    private func appleTVInfoRows(_ device: Device) -> some View {
        LabeledContent(
            String(localized: "Address", comment: "Settings label for an Apple TV's network address"),
            value: device.companionEndpoint?.host ?? device.location
        )
        if let model = device.friendlyModelName ?? device.modelName {
            LabeledContent(
                String(localized: "Model", comment: "Settings label for an Apple TV's model name"),
                value: model
            )
        }
    }

    func formSignature(deviceName: String, deviceIP: String, hidden: Bool) -> String {
        "\(deviceIP)-\(hidden)-\(deviceName)"
    }

    func save() {
        if var device = device {
            let cleanedString = deviceIP.trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "\"", with: "").replacingOccurrences(of: "'", with: "")
            let deviceUrl = addSchemeAndPort(to: cleanedString)
            Log.data.notice("Getting device url \(deviceUrl, privacy: .public)")

            device.name = deviceName
            if !device.isAppleTV {
                device.location = deviceUrl
            }
            device.hiddenAt = hidden ? (device.hiddenAt ?? Date.now) : nil

            let dh = RoamDataHandler.shared
            let savedSignature = currentFormSignature
            Task {
                do {
                    try await dh.setDeviceDetails(device: device)
                    if savedSignature == currentFormSignature {
                        lastSyncedFormSignature = savedSignature
                    }
                } catch {
                    Log.data.info("Error updating device \(error, privacy: .public)")
                    errorMessage = String(localized: "Failed to Save Device Settings", comment: "Alert title when saving a device's settings fails")
                    deviceError = error
                }
            }
        }
    }
}

/// A settings row that asks a Roku to play its remote's lost-remote sound.
/// The result shows in the row, since the form already owns an error alert.
struct FindRemoteRow: View {
    let device: Device

    enum Status: Equatable {
        case idle, sending, sent, failed
    }

    @State var status = Status.idle

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Find Remote", comment: "Settings label for making a Roku remote play a sound")
                Spacer()
                if status == .sending {
                    ProgressView().controlSize(.mini)
                }
                Button(String(localized: "Play Sound", comment: "Button that makes a Roku remote play a sound")) {
                    status = .sending
                    Task { await findRemote() }
                }
                .disabled(status == .sending)
                #if os(macOS)
                    .controlSize(.small)
                #endif
            }

            Group {
                switch status {
                case .sent:
                    Text("Request sent", comment: "Roku accepted Find Remote but cannot confirm sound playback")
                        .foregroundStyle(.secondary)
                case .failed:
                    Text("Couldn't send request", comment: "Shown when the Find Remote request fails")
                        .foregroundStyle(.red)
                case .idle, .sending:
                    EmptyView()
                }
            }
            .font(.callout)
            .lineLimit(nil)
            .fixedSize(horizontal: false, vertical: true)
        }
        .task(id: status) {
            guard status == .sent || status == .failed else { return }
            try? await Task.sleep(for: .seconds(8))
            if !Task.isCancelled { status = .idle }
        }
    }

    private func findRemote() async {
        do {
            try await clickButton(button: .findRemote, device: device)
            status = .sent
            Log.userInteraction.notice("Find Remote sent to \(device.name, privacy: .public)")
        } catch {
            Log.userInteraction.error("Find Remote failed: \(error, privacy: .public)")
            status = .failed
        }
    }
}

#if DEBUG
    #Preview(
        "Device Detail View",
        traits: .fixedLayout(width: 400, height: 300)
    ) {
        DeviceDetailView(deviceId: getTestingDevices()[0].id, dismiss: {})
    }

    #Preview("Find Remote", traits: .fixedLayout(width: 280, height: 210)) {
        Form {
            FindRemoteRow(device: getTestingDevices()[0], status: .failed)
            FindRemoteRow(device: getTestingDevices()[0], status: .sent)
        }
        .formStyle(.grouped)
    }
#endif
