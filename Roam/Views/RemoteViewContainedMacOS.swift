#if os(macOS)
    import AppIntents
    import Foundation
    import Intents
    import os
    import StoreKit
    import SwiftUI
    import TipKit

    let globalToolbarShrinkWidth: CGFloat = 300

    let globalMajorActions: [RemoteButton] = [.power, .playPause, .mute, .headphonesMode]

    enum KeyboardFocus {
        case monitor
    }

    struct RemoteViewContained: View {
        @Environment(\.dismiss) private var dismiss
        @Environment(\.scenePhase) private var scenePhase
        @Environment(\.openSettings) private var openSettings
        @Environment(\.openWindow) private var openWindow
        @Environment(\.requestReview) private var requestReview

        @EnvironmentObject private var appDelegate: RoamAppDelegate

        @State private var devicesLoader = DeviceListLoader(dataHandler: .shared)
        @State private var primaryDeviceLoader = PrimaryDeviceLoader(dataHandler: .shared)
        @State private var messageLoader = MessageListLoader(dataHandler: .shared)
        @State private var scanningActor: DeviceDiscoveryActor?
        @State private var ssdpActor: DeviceDiscoveryActor?
        @State private var buttonPresses: [RemoteButton: Int] = [:]
        @State private var headphonesModeEnabled = false
        @State private var headphonesError: Error?
        @State private var showAudioSyncSheet = false
        @State private var errorTrigger = 0
        @State private var columnVisibility: NavigationSplitViewVisibility = .all

        @FocusState private var focusKeyboardMonitor: KeyboardFocus?

        @AppStorage(UserDefaultKeys.localNetworkPermissionGranted) private
            var networkPermissionGranted = false
        @AppStorage(UserDefaultKeys.shouldScanIPRangeAutomatically) private
            var shouldScanIPRangeAutomatically = true
        @Namespace private var animation

        private let keyboardShortcutsTip = KeyboardShortcutsRemoteTip()
        private let pasteToPlayTip = PasteToPlayTip()
        @State private var keyboardTipShowing = false
        @State private var pasteTipShowing = false

        private let isInMenuBar: Bool

        init(isInMenuBar: Bool = false) {
            self.isInMenuBar = isInMenuBar
        }

        /// Two rows plus a tip card overflow the default 680pt window and clip
        /// the tip at the bottom edge, so a row gives way while a tip shows.
        private var appLinkRows: Int {
            !isInMenuBar && (keyboardTipShowing || pasteTipShowing) ? 1 : 2
        }

        private var deviceIds: [String] {
            devicesLoader.devices ?? []
        }

        private var isLoadingDevices: Bool {
            if devicesLoader.isLoading || primaryDeviceLoader.isLoading
                || devicesLoader.devices == nil
            {
                return true
            }

            guard let devices = devicesLoader.devices, !devices.isEmpty else {
                return false
            }

            guard let selectedDevice else {
                return true
            }

            return !devices.contains(selectedDevice.id)
        }

        private var ecpSession: ECPWebsocketClient? {
            appDelegate.ecpMonitor.ecpClient
        }

        private var remote: DeviceRemote? {
            appDelegate.ecpMonitor.remote
        }

        private var isAppleTV: Bool {
            selectedDevice?.isAppleTV ?? false
        }

        private var ecpSessionState: ECPMonitor {
            appDelegate.ecpMonitor
        }

        private var headphonesModeDisabled: Bool {
            !(selectedDevice?.supportsDatagram ?? true)
        }

        /// `-HeadphonesModePreview YES` shows the mode on for screenshots
        /// without starting the audio stream.
        private var headphonesModeShown: Bool {
            #if DEBUG
                if UserDefaults.standard.bool(forKey: "HeadphonesModePreview") {
                    return selectedDevice != nil
                }
            #endif
            return headphonesModeEnabled
        }

        private var devicePresence: DevicePresence {
            DeviceLivenessMonitor.shared.presence(selectedDevice)
        }

        /// True when the device tells us it isn't a TV, i.e. a stick or Express
        /// with no speakers of its own. Volume still gets sent - it leaves over
        /// HDMI-CEC - this only drives a one-time hint about enabling CEC.
        private var volumeRoutedOverHDMI: Bool {
            selectedDevice?.isTV == false
        }

        private var voiceCommands: VoiceCommandController {
            appDelegate.voiceCommands
        }

        private var hidesAppsForVoice: Bool {
            showsVoiceCommands && voiceCommands.phase != .idle
        }

        private var showsVoiceCommands: Bool {
            selectedDevice != nil && voiceCommands.isAvailable(appleTV: isAppleTV)
        }

        private var networkMonitor: NetworkMonitor {
            appDelegate.networkMonitor
        }

        private var runningInPreview: Bool {
            ProcessInfo.processInfo.environment["XCODE_RUNNING_FOR_PREVIEWS"] == "1"
        }

        private var scanSSDP: Bool {
            shouldScanIPRangeAutomatically
        }

        private var selectedDevice: Device? {
            primaryDeviceLoader.device
        }

        private var unreadMessages: Int {
            messageLoader.unreadCount
        }

        private var minimumDetailWidth: CGFloat { 360 }

        private var minimumContentHeight: CGFloat? {
            isInMenuBar ? nil : 620
        }

        var body: some View {
            // Top of the macOS view tree, and so the re-entry point for any
            // recursion that runs through our own views. Also where the
            // main-thread stack gets measured - see `RenderTrace`.
            // swiftlint:disable:next redundant_discardable_let
            let _ = RenderTrace.body("macOS.RemoteViewContained")
            configuredContent
        }

        @ViewBuilder
        private var content: some View {
            if isInMenuBar {
                if isLoadingDevices {
                    VStack(spacing: 0) {
                        menuBarHeader
                        loadingDevicesView
                    }
                } else if deviceIds.isEmpty {
                    VStack(spacing: 0) {
                        menuBarHeader
                        noDevicesView
                    }
                } else {
                    menuBarRemoteView
                        .buttonStyle(.bordered)
                }
            } else {
                mainRemoteView
            }
        }

        private var menuBarHeader: some View {
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                settingsToolbarButtons
            }
            .padding(.horizontal, 12)
            .padding(.top, 10)
            .padding(.bottom, 16)
            .buttonStyle(.accessoryBar)
        }

        // This chain used to live in one `configuredContent` getter. Every
        // modifier application allocas a new, larger `ModifiedContent` value
        // sized from runtime type metadata, and nothing is released until the
        // getter returns -- the single property accumulated 127 live allocas,
        // a large slice of the 8 MB main stack on every rebuild of the tree.
        // Split into stages, each stage's temporaries pop when it returns.
        //
        // Keep these separate, and keep the modifier order exactly as it is:
        // the order is part of the view's identity.
        private var focusedContent: some View {
            content
                .buttonStyle(.glassIfSupported)
                .task {
                    guard !runningInPreview else { return }

                    focusKeyboardMonitor = .monitor
                    while !Task.isCancelled {
                        try? await Task.sleep(duration: 1)

                        if focusKeyboardMonitor == nil, !sheetIsOpen {
                            focusKeyboardMonitor = .monitor
                        }
                    }
                }
                .defaultFocus($focusKeyboardMonitor, .monitor, priority: .userInitiated)
                .onChange(of: focusKeyboardMonitor) {
                    if focusKeyboardMonitor == nil {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                            if !sheetIsOpen {
                                focusKeyboardMonitor = .monitor
                            }
                        }
                    }
                }
        }

        /// Reclaiming focus while a sheet is up steals the keyboard from the sheet's fields.
        private var sheetIsOpen: Bool {
            NSApp.windows.contains { $0.isVisible && $0.sheetParent != nil }
        }

        private var dataLoadingContent: some View {
            focusedContent
                .task {
                    await RoamDataHandler.shared.initialize()
                }
                .task(id: deviceIds) {
                    await ensureSelectedDevice()
                }
                // The window's own status dot, and every dot in the menu-bar
                // device menu, come from these probes - the ECP session only
                // keeps the connected device's record current.
                .probingDeviceLiveness(deviceIds, isActive: scenePhase != .background)
                // Re-probe whenever the app returns to the foreground so the
                // permission banner clears (or appears) without a relaunch.
                .task(id: scenePhase) {
                    guard scenePhase != .background else { return }
                    do {
                        Log.network.notice(
                            "\("Checking", privacy: .public) for local network permission")
                        let permission = try await requestLocalNetworkAuthorization()
                        Log.network.notice(
                            "Got permission check result \(permission, privacy: .public)")
                        networkPermissionGranted = permission
                    } catch {
                        Log.network.error(
                            "Error requesting local network authorization \(error, privacy: .public)"
                        )
                    }
                }
        }

        private var discoveryContent: some View {
            dataLoadingContent
                .onAppear {
                    Log.lifecycle.notice("Showing \(#fileID, privacy: .public) view")
                    Log.scanning.notice(
                        "RemoteViewContained creating discovery actors scanSSDP=\(scanSSDP, privacy: .public) selectedDeviceId=\(selectedDevice?.id ?? "nil", privacy: .public)"
                    )
                    scanningActor = DeviceDiscoveryActor()
                    ssdpActor = DeviceDiscoveryActor()
                }
                .onDisappear {
                    Log.lifecycle.notice("Closing \(#fileID, privacy: .public) view")
                }
                .task(id: "\(ssdpActor != nil && scanSSDP)", priority: .background) {
                    let actorReady = ssdpActor != nil
                    Log.scanning.notice(
                        "RemoteViewContained SSDP task fired actorReady=\(actorReady, privacy: .public) scanSSDP=\(scanSSDP, privacy: .public) selectedDeviceId=\(selectedDevice?.id ?? "nil", privacy: .public)"
                    )
                    guard scanSSDP else {
                        Log.scanning.notice(
                            "RemoteViewContained SSDP task skipping because scanSSDP is false")
                        return
                    }
                    guard let ssdpActor else {
                        Log.scanning.warning(
                            "RemoteViewContained SSDP task skipping because ssdpActor is nil")
                        return
                    }

                    Log.scanning.notice("RemoteViewContained starting continual SSDP scan")
                    await ssdpActor.scanSSDPContinually()
                    Log.scanning.notice("RemoteViewContained continual SSDP scan returned")
                }
                .task(
                    id:
                        "\(scanningActor != nil && selectedDevice == nil && scanSSDP)-\(networkMonitor.networkConnection)"
                ) {
                    let actorReady = scanningActor != nil
                    Log.scanning.notice(
                        "RemoteViewContained IPV4 task fired actorReady=\(actorReady, privacy: .public) scanSSDP=\(scanSSDP, privacy: .public) selectedDeviceId=\(selectedDevice?.id ?? "nil", privacy: .public) networkConnection=\(String(describing: networkMonitor.networkConnection), privacy: .public)"
                    )
                    guard scanSSDP else {
                        Log.scanning.notice(
                            "RemoteViewContained IPV4 task skipping because scanSSDP is false")
                        return
                    }
                    guard selectedDevice == nil else {
                        Log.scanning.notice(
                            "RemoteViewContained IPV4 task skipping because selectedDevice is not nil"
                        )
                        return
                    }
                    guard let scanningActor else {
                        Log.scanning.warning(
                            "RemoteViewContained IPV4 task skipping because scanningActor is nil")
                        return
                    }

                    Log.scanning.notice("RemoteViewContained starting IPV4 scan")
                    await scanningActor.scanIPV4Once()
                    Log.scanning.notice("RemoteViewContained IPV4 scan returned")
                }
        }

        private var sessionContent: some View {
            discoveryContent
                .task(id: selectedDevice?.id, priority: .medium) {
                    for await _ in exponentialBackoff(min: 30, max: 3600) {
                        if let selectedDevice, selectedDevice.isAppleTV {
                            if let session = ecpSessionState.appleTVSession, session.deviceID == selectedDevice.id {
                                await session.refreshApps()
                            }
                        } else if let selectedDevice, let ecpSession {
                            Log.connection
                                .info(
                                    "Refreshing device \(selectedDevice.location, privacy: .public) after backoff"
                                )
                            if Task.isCancelled {
                                return
                            }
                            let handler = RoamDataHandler.shared
                            await handler.refreshDevice(
                                client: ECPWebsocketRefreshClient(
                                    id: selectedDevice.id,
                                    client: ecpSession,
                                    location: selectedDevice.location
                                )
                            )
                        } else {
                            Log.connection
                                .info("No selected device to refresh")
                            return
                        }
                    }
                }
                .task(id: selectedDevice?.location, priority: .medium) {
                    Log.connection
                        .notice(
                            "Creating ecp session with location \(String(describing: selectedDevice?.location), privacy: .public)"
                        )
                    ecpSessionState.setDevice(selectedDevice)
                    appDelegate.voiceCommands.setDevice(selectedDevice)
                }
                .task(id: "\(headphonesModeEnabled),\(selectedDevice?.location ?? "--")") {
                    guard headphonesModeEnabled else {
                        return
                    }
                    defer {
                        headphonesModeEnabled = false
                    }

                    if let device = selectedDevice, let ecpSession {
                        do {
                            try await listenContinually(
                                ecpSession: ecpSession,
                                location: device.location,
                                rtcpPort: device.rtcpPort,
                                deviceId: device.id
                            )
                            Log.headphones.notice(
                                "Listencontinually returned \(#fileID, privacy: .public)"
                            )
                        } catch {
                            Log.headphones.warning(
                                "Catching error in pl handler \(error, privacy: .public)")
                            if !(error is CancellationError) {
                                Log.headphones.notice(
                                    "Non-cancellation error in PL \(#fileID, privacy: .public)")
                                errorTrigger += 1
                                headphonesError = error
                            }
                        }
                    }
                }
                .onChange(of: voiceCommands.successCount) { oldCount, newCount in
                    guard newCount > oldCount else { return }
                    recordReviewAction(weight: 3, isDelightMoment: true, delay: .milliseconds(1200))
                }
                .task(id: "\(headphonesModeEnabled),\(selectedDevice?.location ?? "--")-review") {
                    guard headphonesModeEnabled, selectedDevice != nil else { return }
                    try? await Task.sleep(for: .seconds(4))
                    guard !Task.isCancelled, headphonesModeEnabled, headphonesError == nil else { return }
                    recordReviewAction(weight: 3, isDelightMoment: true)
                }
        }

        private var configuredContent: some View {
            sessionContent
                .onKeyDown({ key in pressKey(key.key, modifiers: key.modifiers) }, enabled: true)
                .onWindowFocused {
                    Log.lifecycle.notice("\(#fileID, privacy: .public) becoming key window")
                    appDelegate.navigationPath.focusedWindow = .remote
                }
                .sensoryFeedback(.error, trigger: errorTrigger)
                .alertingError(message: String(localized: "Headphones mode error", comment: "Alert title when headphones mode fails to start or stops with an error"), error: $headphonesError)
                .sheet(isPresented: appDelegate.navigationPath.showingAddDevice(for: .remote)) {
                    AddDeviceFlow()
                }
                .sheet(isPresented: $showAudioSyncSheet) {
                    if let device = selectedDevice {
                        AudioSyncSheet(
                            deviceId: device.id,
                            deviceName: device.name,
                            device: device,
                            ecpSession: ecpSession,
                            isHeadphonesActive: headphonesModeEnabled,
                            onStartHeadphones: {
                                headphonesModeEnabled = true
                            }
                        )
                    }
                }
                .sheet(
                    isPresented: Binding(
                        get: {
                            appDelegate.navigationPath.showingEditDevice(for: .remote).wrappedValue
                                != nil
                        },
                        set: { newValue in
                            if !newValue {
                                appDelegate.navigationPath.showingEditDevice(for: .remote)
                                    .wrappedValue = nil
                            }
                        }
                    )
                ) {
                    EditDeviceSheet(
                        deviceIdToEdit: appDelegate.navigationPath.showingEditDevice(for: .remote)
                    )
                }
                .frame(minHeight: minimumContentHeight)
        }

        private var loadingDevicesView: some View {
            VStack(spacing: 14) {
                Spacer()

                Image(systemName: "rays")
                    .font(.system(size: 24, weight: .regular))
                    .foregroundStyle(.secondary)
                    .symbolEffect(.variableColor)

                Text("Loading devices")
                    .font(.title3)
                    .foregroundStyle(.secondary)

                Spacer()

                NetworkConnectivityBanner()
            }
            .padding(.horizontal, 24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityElement(children: .combine)
        }

        private var noDevicesView: some View {
            VStack(spacing: 18) {
                Spacer()

                Label("Scanning for devices", systemImage: "rays")
                    .labelStyle(.titleAndIcon)
                    .font(.title3)
                    .symbolEffect(.variableColor)
                    .padding()
                    .glowing()

                Button("Add a device manually", systemImage: "plus") {
                    appDelegate.navigationPath.showAddDevice = true
                }
                .labelStyle(.titleAndIcon)
                .controlSize(.small)
                .customKeyboardShortcut(.addDevice)

                Spacer()

                NetworkConnectivityBanner()
            }
            .padding(.horizontal, 24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }

        private var menuBarRemoteView: some View {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    MacDeviceToolbarMenu(
                        deviceIds: deviceIds,
                        selectedDevice: selectedDevice,
                        selection: deviceSelection
                    )
                    .menuStyle(.button)

                    Spacer(minLength: 12)

                    if showsVoiceCommands {
                        VoiceCommandButton(controller: voiceCommands, diameter: 26, showsTip: false)
                    }
                    settingsToolbarButtons
                }
                .padding(.horizontal, 12)
                .padding(.top, 10)
                .padding(.bottom, 16)
                .buttonStyle(.accessoryBar)

                remoteDetail
            }
        }

        private var mainRemoteView: some View {
            DeviceSplitRoot(minimumDetailWidth: minimumDetailWidth) { _ in
                remoteDetail
            }
            .toolbar {
                settingsNavigationToolbarContent
            }
            .tint(.none)
        }

        @ToolbarContentBuilder
        private var settingsNavigationToolbarContent: some ToolbarContent {
            ToolbarItem(id: "settings-flexible-space") {
                Spacer()
            }

            ToolbarItem(id: "voice-command") {
                if showsVoiceCommands {
                    VoiceCommandButton(controller: voiceCommands, diameter: 26)
                }
            }

            ToolbarItem(id: "settings") {
                settingsToolbarButtons
                    .buttonStyle(.accessoryBar)
            }
        }

        @ViewBuilder
        private var settingsToolbarButtons: some View {
            if isInMenuBar {
                Button {
                    openWindow(id: "main")
                    dismiss()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                        NSApp.forceFront("main")
                    }
                } label: {
                    Label("Open main window", systemImage: "macwindow.on.rectangle")
                }
                .labelStyle(.iconOnly)
            } else {
                Button {
                    openSettings()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                        NSApp.forceFront("com_apple_SwiftUI_Settings_window")
                    }
                } label: {
                    Label("Settings", systemImage: "gear")
                }
                .labelStyle(.iconOnly)
                .accessibilityIdentifier("SettingsButton")
            }
        }

        @ViewBuilder
        private var deviceTitleHeader: some View {
            if let deviceName = selectedDevice?.name {
                HStack(spacing: 8) {
                    DevicePresenceIndicator(presence: devicePresence)
                    Text(deviceName)
                        .font(.headline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .accessibilityElement(children: .combine)
            }
        }

        private var remoteDetail: some View {
            ZStack {
                Color.clear

                VStack(spacing: 0) {
                    if !isInMenuBar {
                        deviceTitleHeader
                            .padding(.top, 6)
                            .padding(.bottom, 14)
                    }

                    Spacer(minLength: 10)

                    remoteControls
                        .customAccentColorForeground()
                        .tint(.none)
                        .disabled(selectedDevice == nil)
                        .font(.title2)
                        .fontDesign(.rounded)
                        .controlSize(.small)
                        .labelStyle(.iconOnly)

                    if unreadMessages > 0 && !inScreenshotTestingContext() {
                        NotificationBanner(
                            message: String(
                                localized: "The developer chatted you back",
                                comment:
                                    "Notification indicator that there was is message response waiting to be read"
                            ),
                            onClick: {
                                openWindow(id: "messages")
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                                    NSApp.forceFront("messages")
                                }
                            },
                            level: .info
                        )
                        .padding(.top, 12)
                    }

                    NetworkConnectivityBanner(device: selectedDevice)
                        .padding(.top, unreadMessages > 0 ? 6 : 12)

                    Spacer(minLength: 0)

                    if !isInMenuBar && !inScreenshotTestingContext() {
                        // On macOS 26/27, TipView reports a huge ideal height
                        // to layout (its rendered card is ~100pt). The detail
                        // column's hosting view adopts that as its intrinsic
                        // height, the NSSplitView inflates to ~3300pt, and the
                        // whole split view gets vertically centered - clipping
                        // the sidebar's device list above the window. Bounding
                        // the tips' height keeps the split view at window size.
                        TipView(keyboardShortcutsTip)
                            .customAccentColorTint()
                            .frame(minHeight: 0, maxHeight: 120)
                        TipView(pasteToPlayTip)
                            .customAccentColorTint()
                            .frame(minHeight: 0, maxHeight: 120)
                    }
                }
                .padding(.horizontal, 24)
                .padding(.bottom, 16)
            }
            .overlay {
                if showsVoiceCommands {
                    VoiceCommandOverlay(controller: voiceCommands, bottomPadding: 12)
                }
            }
            .task {
                // Once the keyboard tip is dismissed, allow the paste-to-play
                // tip to appear afterwards so the two never overlap.
                for await status in keyboardShortcutsTip.statusUpdates {
                    if case .available = status { keyboardTipShowing = true } else { keyboardTipShowing = false }
                    if case .invalidated = status {
                        PasteToPlayTip.keyboardTipDismissed = true
                    }
                }
            }
            .task {
                for await status in pasteToPlayTip.statusUpdates {
                    if case .available = status { pasteTipShowing = true } else { pasteTipShowing = false }
                }
            }
        }

        private var remoteControls: some View {
            VStack(alignment: .center, spacing: 30) {
                VStack(alignment: .center, spacing: 30) {
                    TopBar(
                        pressCounter: buttonPressCount,
                        action: pressButton,
                        usesNativeGlassButtons: isInMenuBar
                    )
                    .matchedGeometryEffect(id: "topBar", in: animation)
                    .focusSection()

                    CenterController(
                        pressCounter: buttonPressCount,
                        action: pressButton,
                        usesNativeGlassButtons: isInMenuBar
                    )
                    .transition(.scale.combined(with: .opacity))
                    .matchedGeometryEffect(id: "centerController", in: animation)
                    .focusSection()

                    ButtonGrid(
                        pressCounter: buttonPressCount,
                        action: pressButton,
                        enabled: headphonesModeShown ? Set([.headphonesMode]) : Set([]),
                        disabled: Set([]),
                        usesNativeGlassButtons: isInMenuBar,
                        volumeRoutedOverHDMI: volumeRoutedOverHDMI,
                        headphonesModeUnsupported: headphonesModeDisabled,
                        hidesHeadphonesMode: isAppleTV,
                        onAudioSync: { showAudioSyncSheet = true }
                    )
                    .transition(.scale.combined(with: .opacity))
                    .matchedGeometryEffect(id: "buttonGrid", in: animation)
                    .focusSection()
                }
                .fixedSize()

                if selectedDevice != nil {
                    AppLinksView(
                        deviceId: selectedDevice?.udn,
                        rows: appLinkRows,
                        handleOpenApp: launchApp,
                    )
                    .matchedGeometryEffect(id: "appLinksBar", in: animation)
                    // The voice card sits here; the apps step aside rather than show half-covered.
                    .opacity(hidesAppsForVoice ? 0 : 1)
                    .animation(.easeOut(duration: 0.2), value: hidesAppsForVoice)
                    .sensoryFeedback(SensoryFeedback.impact, trigger: buttonPressCount(.inputAV1))
                    .frame(maxWidth: .infinity)
                }
            }
            .frame(maxWidth: .infinity)
        }

        private var deviceSelection: Binding<String?> {
            Binding<String?> {
                selectedDevice?.id
            } set: { deviceId in
                guard let deviceId else { return }
                Task {
                    do {
                        try await RoamDataHandler.shared.makePrimaryDevice(id: deviceId)
                    } catch {
                        Log.userInteraction.error(
                            "Error setting selected device \(error, privacy: .public)")
                    }
                }
            }
        }

        /// Restores the device the user was last on, and only picks a different
        /// one when that device is gone.
        ///
        /// This used to decide off `selectedDevice`, which comes from a loader
        /// that publishes asynchronously - so on launch it usually ran while
        /// the primary device was still nil and immediately overwrote the
        /// remembered device with whatever sat at the top of the list. The data
        /// handler already has the loaded state, so it makes the call.
        private func ensureSelectedDevice() async {
            do {
                try await RoamDataHandler.shared.ensureValidPrimaryDevice()
            } catch {
                Log.userInteraction.error(
                    "Error setting initial selected device \(error, privacy: .public)")
            }
        }

        private func buttonPressCount(_ key: RemoteButton) -> Int {
            buttonPresses[key] ?? 0
        }

        private func donateAppLaunchIntent(_ link: AppLink) {
            let intent = LaunchAppIntent()
            intent.app = link
            intent.device = selectedDevice
            intent.donate()
        }

        private func donateButtonIntent(_ key: RemoteButton) {
            switch key {
            case .power:
                let intent = PowerIntent()
                intent.device = selectedDevice
                intent.donate()
            case .select:
                let intent = OkIntent()
                intent.device = selectedDevice
                intent.donate()
            case .mute:
                let intent = MuteIntent()
                intent.device = selectedDevice
                intent.donate()
            case .volumeUp:
                let intent = VolumeUpIntent()
                intent.device = selectedDevice
                intent.donate()
            case .volumeDown:
                let intent = VolumeDownIntent()
                intent.device = selectedDevice
                intent.donate()
            case .playPause:
                let intent = PlayIntent()
                intent.device = selectedDevice
                intent.donate()
            default:
                return
            }
        }

        @MainActor
        private func recordReviewAction(
            weight: Int = 1,
            isDelightMoment: Bool = false,
            delay: Duration = .milliseconds(500)
        ) {
            guard !runningInPreview, !inUITestingContext(), !inScreenshotTestingContext() else {
                return
            }
            guard ReviewPromptPolicy.recordActionAndShouldPrompt(
                weight: weight,
                isDelightMoment: isDelightMoment
            ) else {
                return
            }
            Task { @MainActor in
                try? await Task.sleep(for: delay)
                requestReview()
            }
        }

        private func incrementButtonPressCount(_ key: RemoteButton) {
            buttonPresses[key] = (buttonPresses[key] ?? 0) + 1
        }

        private func launchApp(_ app: AppLink) {
            donateAppLaunchIntent(app)
            incrementButtonPressCount(.inputAV1)
            Task {
                guard let remote else { return }
                do {
                    try await remote.launchApp(app.id)
                    recordReviewAction()
                } catch {
                    Log.connection.error(
                        "Error opening app \(app.id, privacy: .public): \(error, privacy: .public)")
                }
            }
        }

        private func pressButton(_ button: RemoteButton) {
            incrementButtonPressCount(button)
            KeyboardShortcutsRemoteTip.usedRemote.sendDonation()
            donateButtonIntent(button)
            if button == .headphonesMode {
                if !isAppleTV {
                    headphonesModeEnabled.toggle()
                }
                return
            }

            let isMajor = globalMajorActions.contains(button)
            Task {
                guard let remote else { return }
                do {
                    try await remote.pressButton(button)
                    if isMajor {
                        recordReviewAction()
                    }
                } catch {
                    Log.connection.notice(
                        "Error sending button to device via ecp: \(error, privacy: .public)")
                }
            }
            #if DEBUG
                // Crash-recovery exercise, on only with `-SimulateDebugCrashes`
                // and never during UI or screenshot capture, where a random
                // fatalError corrupts the run.
                if CommandLine.arguments.contains("-SimulateDebugCrashes"),
                    Int.random(in: 1...100_000_000) == 1, !inUITestingContext()
                {
                    fatalError("Debug crash simulation")
                }
            #endif
        }

        private func pressKey(_ key: KeyEquivalent, modifiers: EventModifiers) {
            Task {
                await pressKeyAsync(key, modifiers: modifiers)
            }
        }

        private func pressKeyAsync(_ key: KeyEquivalent, modifiers: EventModifiers) async {
            let character = key.character
            Log.userInteraction.debug("Getting keyboard press \(character, privacy: .public)")
            KeyboardShortcutsRemoteTip.usedRemote.sendDonation()
            var isMajor = false
            if let button = RemoteButton.fromCharacter(character: character) {
                incrementButtonPressCount(button)
                isMajor = globalMajorActions.contains(button)
                donateButtonIntent(button)
            }

            if let remote {
                do {
                    try await remote.pressCharacter(
                        getModifiedCharacter(key, modifiers: modifiers))
                    if isMajor {
                        recordReviewAction()
                    }
                } catch {
                    Log.connection
                        .error(
                            "Error pressing character \(key.character, privacy: .public) on device \(error, privacy: .public)"
                        )
                }
            }
        }
    }

    private struct MacDeviceToolbarMenu: View {
        let deviceIds: [String]
        let selectedDevice: Device?
        let selection: Binding<String?>

        private var isOnline: Bool {
            DeviceLivenessMonitor.shared.isOnline(selectedDevice)
        }

        var body: some View {
            // Menus rebuild their content on every evaluation, and a menu whose
            // label depends on state its own content changes is the classic
            // AppKit-side re-entry loop.
            // swiftlint:disable:next redundant_discardable_let
            let _ = RenderTrace.body("macOS.DeviceToolbarMenu")
            Menu {
                ForEach(deviceIds, id: \.self) { deviceId in
                    MacDeviceToolbarMenuItem(id: deviceId, selectedDeviceId: selectedDevice?.id) {
                        selection.wrappedValue = deviceId
                    }
                }
            } label: {
                (Text(Image(systemName: "circle.fill"))
                    .foregroundStyle(isOnline ? Color.green : Color.secondary.opacity(0.5))
                    .font(.system(size: 8))
                    .baselineOffset(2)
                    + Text("  ")
                    + Text(selectedDevice?.name ?? String(localized: "Device", comment: "TV Device Selection Option")))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: 140, alignment: .leading)
            }
        }
    }

    private struct MacDeviceToolbarMenuItem: View {
        @State private var deviceLoader: DeviceLoader

        let id: String
        let selectedDeviceId: String?
        let action: () -> Void

        init(id: String, selectedDeviceId: String?, action: @escaping () -> Void) {
            self.id = id
            self.selectedDeviceId = selectedDeviceId
            self.action = action
            _deviceLoader = State(initialValue: DeviceLoader(deviceId: id, dataHandler: .shared))
        }

        var body: some View {
            // swiftlint:disable:next redundant_discardable_let
            let _ = RenderTrace.body("macOS.DeviceToolbarMenuItem")
            Button(action: action) {
                Label(
                    deviceLoader.device?.name ?? String(localized: "Loading…", comment: "Placeholder shown on a device card while its record loads"),
                    systemImage: selectedDeviceId == id ? "checkmark" : "tv")
            }
        }
    }

    #if DEBUG
        #Preview(
            "Remote macOS",
            traits: .sampleData, .fixedLayout(width: 780, height: 620)
        ) {
            RemoteView()
                .environmentObject(RoamAppDelegate())
        }
    #endif
#endif
