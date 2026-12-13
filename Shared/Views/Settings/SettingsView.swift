import os
import SwiftUI
#if !os(watchOS)
import RoamAppleTV
#endif
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

#if os(visionOS)
let deviceIconSize: CGFloat = 42.0
let circleSize: CGFloat = 14
#elseif os(macOS)
let deviceIconSize: CGFloat = 32.0
let circleSize: CGFloat = 10
#else
let deviceIconSize: CGFloat = 24.0
let circleSize: CGFloat = 10
#endif

struct SettingsView: View {
#if os(macOS)
    @Environment(\.openWindow) private var openWindow
#endif

    @Environment(\.scenePhase) private var scenePhase

    @State private var deviceListLoader = DeviceListLoader(dataHandler: .shared)
#if !os(watchOS)
    @State private var appleTVPairing: AppleTVService?
    @State private var unpairedAppleTVs = UnpairedAppleTVList()
#endif
    @State private var hiddenDeviceListLoader = HiddenDeviceListLoader(dataHandler: .shared)
    @State private var messageLoader = MessageListLoader(dataHandler: .shared)
    @State private var allDevices: [Device]?
    @State private var deletingIds: Set<String> = []
    @Binding var path: [NavigationDestination]
    let destination: SettingsDestination

    @State private var scanningActor: DeviceDiscoveryActor!
    @State private var ssdpActor: DeviceDiscoveryActor!
    @State private var isScanning: Bool = false

    #if os(watchOS)
    @State private var showingAddDeviceSheet: Bool = false
    @AppStorage(UserDefaultKeys.watchPrivateListeningEnabled) private var watchPrivateListeningEnabled = false
    #endif

    @State private var showWatchOSNote = false

#if os(watchOS)
    @EnvironmentObject private var appDelegate: RoamWatchAppDelegate
#else
    @EnvironmentObject private var appDelegate: RoamAppDelegate
#endif
    @Environment(\.layoutDirection) var layoutDirection

    @Environment(\.self) var env

    @Environment(\.dismiss) private var dismiss

    @AppStorage(UserDefaultKeys.shouldScanIPRangeAutomatically) private var scanIpAutomatically: Bool = true
    @AppStorage(UserDefaultKeys.shouldControlVolumeWithHWButtons) private var controlVolumeWithHWButtons: Bool = true
#if !os(watchOS)
    @AppStorage(UserDefaultKeys.voiceSearchEnabled) private var voiceSearchEnabled: Bool = true
    @State private var showVoiceSearchInfo: Bool = false
#endif
#if os(iOS)
    @AppStorage(UserDefaultKeys.touchPadEnabled) private var touchPadEnabled: Bool = false
    @State private var showingTouchPadLegend = false
#endif
    @AppStorage(UserDefaultKeys.showMenuBar) private var showMenuBar: Bool = false
    @AppStorage(UserDefaultKeys.userMajorActionCount) private var majorActionsCount: Int = 0

    @State private var customAccentColor: Color = .accentColor

    @State private var variableColor: CGFloat = 0.0
    @State private var deviceError: Error?

#if !os(watchOS)
    @State private var tipStore = TipStore.shared
    // `-OpenTipJar` presents the sheet from first appear, matching how
    // `-OpenKeyboard` seeds its state. Driving Settings -> "Buy me a coffee"
    // through XCUI is the same brittle chain the Settings capture already
    // gave up on, and the App Store review screenshot has to be reproducible.
    @State private var showingTipJar: Bool = CommandLine.arguments.contains("-OpenTipJar")
#endif

    #if !os(watchOS)
    func initiateScan() {
        Log.scanning.notice(
            "Manual settings scan requested scanningActorReady=\(scanningActor != nil, privacy: .public) ssdpActorReady=\(ssdpActor != nil, privacy: .public) scanIpAutomatically=\(scanIpAutomatically, privacy: .public) visibleDeviceCount=\(devices.count, privacy: .public)"
        )
        Task {
            guard let scanningActor, let ssdpActor else {
                Log.scanning.warning("Manual settings scan skipped because discovery actors are not ready")
                return
            }

            self.isScanning = true
            defer {
                 self.isScanning = false
            }

            await performManualDeviceScan(ipv4Actor: scanningActor, ssdpActor: ssdpActor)
        }
    }
    #endif

    func saveCustomAccentColor(_ color: Color?) {
        if let color {
            let resolved = color.resolve(in: env)
            Log.data.notice("Setting color to \(resolved)")
            UserDefaults.standard.setColor(resolved, forKey: UserDefaultKeys.customAccentColor)
        } else {
            Log.data.notice("Resetting color")
            UserDefaults.standard.removeObject(forKey: UserDefaultKeys.customAccentColor)
        }
    }

    func loadCustomAccentColor() {
        customAccentColor = UserDefaults.standard.color(forKey: UserDefaultKeys.customAccentColor) ?? .accentColor
    }

    private var allDevicesById: [String: Device] {
        #if DEBUG
        if let snapshot = PreviewSnapshot.current {
            return Dictionary(uniqueKeysWithValues: snapshot.devices.map { ($0.id, $0) })
        }
        #endif
        return Dictionary((allDevices ?? []).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }

    var devices: [Device] {
        (deviceListLoader.devices ?? []).compactMap { allDevicesById[$0] }
            .filter { $0.visible && !deletingIds.contains($0.id) }
    }

    var hiddenDevices: [Device] {
        (hiddenDeviceListLoader.devices ?? []).compactMap { allDevicesById[$0] }
            .filter { $0.hiddenAt != nil && !deletingIds.contains($0.id) }
    }

    private var allDeviceIds: [String] {
        (deviceListLoader.devices ?? []) + (hiddenDeviceListLoader.devices ?? [])
    }

    private var allDeviceRefreshKey: String {
        "\(allDeviceIds.joined(separator: "|"))-\(deviceListLoader.revision)-\(hiddenDeviceListLoader.revision)"
    }

    private var unreadMessages: Int {
        messageLoader.unreadCount
    }

    var body: some View {
        if runningInPreview {
            bodyContent
        } else {
            bodyContent
                .onAppear {
                    Log.lifecycle.notice("Showing \(#fileID, privacy: .public) view")
                    loadCustomAccentColor()
#if !os(watchOS)
                    appDelegate.voiceCommands.isEnabled = voiceSearchEnabled
#endif
                }
#if !os(watchOS)
                .onChange(of: voiceSearchEnabled) { _, newValue in
                    appDelegate.voiceCommands.isEnabled = newValue
                }
#endif
                .onDisappear {
                    Log.lifecycle.notice("Closing \(#fileID, privacy: .public) view")
                }
                .onAppear {
                    Log.scanning.notice(
                        "SettingsView creating discovery actors scanIpAutomatically=\(scanIpAutomatically, privacy: .public)"
                    )
                    scanningActor = DeviceDiscoveryActor()
                    ssdpActor = DeviceDiscoveryActor()

                }
                .task(id: allDeviceRefreshKey) {
                    allDevices = await RoamDataHandler.shared.requestAllDevices(allDeviceIds)
                }
#if !os(watchOS)
                // The tip-gated rows here have to show the right lock state
                // without making the user walk through the tip jar first.
                .task {
                    await tipStore.refreshEntitlementsIfStale()
                }
#endif
                // Keeps the status dot next to each device honest - the record's
                // own `lastOnlineAt` only moves for the connected device.
                .probingDeviceLiveness(allDeviceIds, isActive: scenePhase == .active)
#if !os(watchOS)
                .task(id: scenePhase == .active) {
                    guard scenePhase == .active else { return }
                    await AppleTVCandidates.shared.browse()
                }
#endif
#if !os(watchOS)
                .task(id: "\(scanIpAutomatically)-\(discoveryPaused(for: scenePhase))", priority: .background) {
                    Log.scanning.notice(
                        "SettingsView automatic SSDP task fired actorReady=\(ssdpActor != nil, privacy: .public) scanIpAutomatically=\(scanIpAutomatically, privacy: .public)"
                    )
                    guard scanIpAutomatically else {
                        Log.scanning.notice("SettingsView automatic SSDP task skipping because scanIpAutomatically is false")
                        return
                    }
                    // Stop scanning while backgrounded so a discovery-driven write
                    // can't hold the app-group file lock into suspension (0xdead10cc).
                    guard !discoveryPaused(for: scenePhase) else {
                        Log.scanning.notice("SettingsView automatic SSDP task skipping because the app is backgrounded")
                        return
                    }
                    guard let ssdpActor else {
                        Log.scanning.warning("SettingsView automatic SSDP task skipping because ssdpActor is nil")
                        return
                    }

                    await ssdpActor.scanSSDPContinually()
                    Log.scanning.notice("SettingsView automatic continual SSDP scan returned")
                }
#endif
#if os(macOS)
                .onWindowFocused {
                    Log.lifecycle.notice("\(#fileID, privacy: .public) becoming key window")
                    appDelegate.navigationPath.focusedWindow = .settings
                }
#endif
        }
    }

    var bodyContent: some View {
        Form {
            Section {
                if devices.isEmpty {
                    if !hasUnpairedAppleTVs {
                        Text("No devices", comment: "Placeholder for a device selector when there aren't any devices")
                            .foregroundStyle(Color.secondary)
                    }
                } else {
                    ForEach(Array(devices.enumerated()), id: \.element.id) { idx, device in
                        DeviceListItem(device: device, idx: idx)
                    }
#if !os(watchOS)
                    .onMove { fromOffsets, toOffset in
                        Task {
                            do {
                                try await RoamDataHandler.shared.reorderDevices(
                                    fromOffsets: fromOffsets, toOffset: toOffset)
                            } catch {
                                Log.userInteraction.error("Error reordering devices \(error, privacy: .public)")
                            }
                        }
                    }
#endif
                    .onDelete { indexSet in
                        // The list drops the rows at once, so the data source
                        // must too, or UIKit throws on the mismatched row count.
                        let ids = indexSet.compactMap { devices[safe: $0]?.id }
                        deletingIds.formUnion(ids)
                        Task {
                            for id in ids {
                                do {
                                    try await RoamDataHandler.shared.deleteDevice(id: id)
                                } catch {
                                    Log.userInteraction.error("Error deleting device \(error, privacy: .public)")
                                    deletingIds.subtract(ids)
                                    deviceError = error
                                    return
                                }
                            }
                        }
                    }
                    .onChange(of: allDeviceIds) { _, ids in
                        deletingIds.formIntersection(ids)
                    }
                }
#if !os(watchOS)
                ForEach(unpairedAppleTVs.services) { service in
                    UnpairedAppleTVSettingsRow(service: service) { appleTVPairing = service }
                }
#endif
#if os(watchOS)
                addDeviceButton
#endif

#if os(macOS)
                HStack {
                    Spacer()

                    addDeviceButton
                }
#endif
            } header: {
#if os(macOS) || os(visionOS)
                HStack {
                    Text("Devices")
                    Spacer()
                    Button(isScanning ? "Scanning for devices..." : "Scan for devices", systemImage: isScanning ? "rays" : "arrow.clockwise") {
                        initiateScan()
                    }
                    .symbolEffect(.variableColor, isActive: isScanning)
                    .disabled(isScanning)
                    #if os(macOS)
                    .buttonStyle(PaddedHoverButtonStyle(padding: .init(
                        top: 3,
                        leading: 8,
                        bottom: 3,
                        trailing: 8
                    )))
                    #else
                    .buttonStyle(.borderless)
                    #endif
                    .help("Scan for devices")
                    .labelStyle(.iconOnly)
                    .offset(x: layoutDirection == .rightToLeft ? -6 : 6)
                }
#else
                Text("Devices", comment: "Header in device selection menu")
#endif
            } footer: {
#if !os(watchOS) && !os(macOS) && !os(visionOS)
                if isScanning {
                    Label("Scanning for devices...", systemImage: "rays")
                        .symbolEffect(.variableColor, isActive: isScanning)
                        .font(.caption)
                } else {
                    Button(String(localized: "Refresh devices", comment: "Button text to refresh the device list"), systemImage: "arrow.clockwise") {
                        initiateScan()
                    }
                    .font(.caption)
                    .controlSize(.small)
                }
#else
                EmptyView()
#endif
            }

#if os(watchOS)
            Section {
                Toggle(
                    String(localized: "Headphones mode", comment: "Label on a watch settings toggle that shows the private listening button"),
                    isOn: $watchPrivateListeningEnabled
                )
            } footer: {
                Text(
                    "Listen to the TV on headphones paired with your watch. Roam on your iPhone relays the audio, so keep it nearby. Shown only for devices that support it.",
                    comment: "Footer under the watch headphones mode toggle"
                )
            }

            Button(String(localized: "WatchOS Note", comment: "Description on a button to see info about watchOS limitations"), systemImage: "info.circle.fill", action: { showWatchOSNote = true })
                .sheet(isPresented: $showWatchOSNote) {
                    NavigationStack {
                        WatchOSNote()
                    }
                }
#endif

#if !os(watchOS)
            Section(String(localized: "Behavior", comment: "Settings section label")) {
#if os(iOS)
                Toggle(String(localized: "Use volume buttons to control TV volume", comment: "Label on a settings toggle"), isOn: $controlVolumeWithHWButtons)
                touchPadRows
#endif

                #if os(macOS)
                // Deferred for the same reason as `NSApplication.forceFront(_:)`:
                // this is a SwiftUI action, so assigning straight to
                // `$showMenuBar` mutates the `MenuBarExtra(isInserted:)` binding
                // in `RoamApp` from inside the update pass the tap is already
                // running in. SwiftUI turns that into a scene change and
                // re-enters the update it has not finished
                // (`graphDidChange` -> `scenesDidChange` -> ...) -- the same
                // recursion that overflowed the stack in 1.49/1.51, and the one
                // `Roam/ScreenshotCapture.swift` warns must never be triggered
                // at runtime.
                //
                // The hop lets the in-flight update finish, so the scene graph
                // sees the new value on a quiet turn.
                Toggle(
                    String(localized: "Show menu bar icon", comment: "Label on a settings toggle"),
                    isOn: Binding<Bool>(
                        get: { showMenuBar },
                        set: { newValue in
                            DispatchQueue.main.async {
                                showMenuBar = newValue
                            }
                        }
                    )
                )
                #endif

                if showsVoiceSearchSetting {
                    voiceSearchRows
                }

                Toggle(
                    String(localized: "Scan for devices automatically", comment: "Label on a settings toggle"),
                    isOn: Binding<Bool>(get: {
                        return scanIpAutomatically
                    }, set: { newValue in
                        withAnimation {
                            scanIpAutomatically = newValue
                        }
                    })
                )

                if tipStore.hasTipped {
                    HStack {
                        Text("Accent Color", comment: "Label for accent color picker")
                        Spacer()
                        ColorPicker("", selection: Binding(get: { customAccentColor }, set: { c in
                            saveCustomAccentColor(c)
                            customAccentColor = c
                        }), supportsOpacity: false)
                            .labelsHidden()
                        Button(action: {
                            customAccentColor = .accentColor
                            saveCustomAccentColor(nil)
                        }, label: {
                            Image(systemName: "arrow.counterclockwise")
                                .foregroundColor(.secondary)
                                .font(.caption)
                        })
                        .buttonStyle(PlainButtonStyle())
                        .help("Reset to default accent color")
                    }
                } else {
                    Button {
                        showingTipJar = true
                    } label: {
                        HStack(spacing: 12) {
                            Text("Accent Color", comment: "Label for accent color picker")
                                Spacer(minLength: 0)
                            TipToUnlockBadge()
                        }
                        .padding(.vertical, 2)
#if os(macOS)
                        .contentShape(Rectangle())
#endif
                    }
#if os(macOS)
                    .buttonStyle(.plain)
#endif
                }

#if os(iOS)
                Button {
                    if tipStore.hasTipped {
                        path.append(NavigationDestination.appIconDestination)
                    } else {
                        showingTipJar = true
                    }
                } label: {
                    HStack(spacing: 12) {
                        Text("App Icon", comment: "Label for the alternate app icon picker")
                        Spacer(minLength: 0)
                        if tipStore.hasTipped {
                            Image(systemName: "chevron.right")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        } else {
                            TipToUnlockBadge()
                        }
                    }
                    .padding(.vertical, 2)
                }
#endif
            }
#endif

            Section(String(localized: "Other", comment: "Settings section label")) {
#if !os(watchOS)
                NavigationLink(value: NavigationDestination.keyboardShortcutDestinaion, label: {
                    HStack {
                        Label(String(localized: "Keyboard shortcuts", comment: "Label on a link to open the keyboard shortcuts window"), systemImage: "keyboard")
                        Spacer()
                    }
                })
                .customKeyboardShortcut(.keyboardShortcuts)
                .buttonStyle(.borderless)
#if os(macOS)
                .frame(maxWidth: .infinity)
                .contentShape(Rectangle())
                .buttonStyle(.plain)
#endif
#endif
                if majorActionsCount > 5 {
                    ShareLink(
                        item: URL(string: "https://apps.apple.com/us/app/roam-a-better-remote-for-roku/id6469834197")!
                    ) {
                        HStack {
                            Label(String(localized: "Gift Roam to a friend", comment: "Description on a button to share the link to this application"), systemImage: "app.gift")
                            Spacer()
                        }
                    }
#if os(macOS)
                    .frame(maxWidth: .infinity)
                    .contentShape(Rectangle())
                    .buttonStyle(.plain)
#endif
                }

                Button(action: {
#if os(macOS)
                    openWindow(id: "messages")
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                        NSApp.forceFront("messages")
                    }
#else
                    path.append(NavigationDestination.messageDestination)
#endif
                }, label: {
                    HStack {
                        if unreadMessages > 0 {
                            Label(String(localized: "Chat with the Developer", comment: "Label on a button to open the chat window"), systemImage: "message")
#if !os(watchOS)
                                .badge(unreadMessages)
#endif
                        } else {
                            Label(String(localized: "Chat with the Developer", comment: "Label on a button to open the chat window"), systemImage: "message")
                        }
                        Spacer()
                    }
#if os(macOS)
                    .frame(maxWidth: .infinity)
                    .contentShape(Rectangle())
#endif
                })
#if os(macOS)
                .buttonStyle(.plain)
#endif
            }

#if !os(watchOS)
            if showsAdvancedSection {
                advancedSection
            }
#endif

            Section {
#if !os(watchOS)
                Button {
                    showingTipJar = true
                } label: {
                    HStack {
                        Label(
                            String(
                                localized: "Buy me a coffee",
                                comment: "Label on a button that opens the tip jar"
                            ),
                            systemImage: "cup.and.saucer"
                        )
                        Spacer()
                    }
#if os(macOS)
                    .frame(maxWidth: .infinity)
                    .contentShape(Rectangle())
#endif
                }
#if os(macOS)
                .buttonStyle(.plain)
#endif
#endif

                NavigationLink(String(localized: "About", comment: "Text on a navigation link to the about page"), value: NavigationDestination.aboutDestination)
            }
        }
#if !os(watchOS)
        .appleTVPairingSheet(item: $appleTVPairing)
#endif
#if os(watchOS)
        .sheet(isPresented: $showingAddDeviceSheet) {
            NavigationStack {
                AddDeviceFlow()
            }
        }
#elseif os(macOS)
        .sheet(isPresented: appDelegate.navigationPath.showingAddDevice(for: .settings)) {
            AddDeviceFlow()
        }
#endif
// On iOS / visionOS the Add Device sheet is hosted by RemoteRoot.
#if !os(watchOS) && !os(macOS)
        .refreshable {
            initiateScan()
        }
        .toolbar(id: "settings-global") {
            ToolbarItem(id: "add-device", placement: .primaryAction) {
                addDeviceButton
            }
        }
#if os(visionOS)
        .toolbar {
            if destination == .global {
                ToolbarItem(placement: .cancellationAction) {
                    Button(String(localized: "Done", comment: "Button to dismiss the settings sheet")) {
                        dismiss()
                    }
                }
            }
        }
#endif
#endif
#if !os(watchOS)
        .navigationTitle(String(localized: "Settings", comment: "Navigation title on the settings page"))
#endif
        .formStyle(.grouped)
#if !os(watchOS)
        .sheet(isPresented: $showingTipJar) {
            NavigationStack {
                TipJarView()
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button(String(localized: "Done", comment: "Button to dismiss the tip jar sheet")) {
                                showingTipJar = false
                            }
                        }
                    }
            }
        }
#endif
        .alertingError(message: String(localized: "Failed to Delete Device", comment: "Alert title when deleting a device fails"), error: $deviceError)
        .customAccentColorTint()
    }

    private var hasUnpairedAppleTVs: Bool {
#if os(watchOS)
        false
#else
        !unpairedAppleTVs.services.isEmpty
#endif
    }

#if !os(watchOS)
    private var showsVoiceSearchSetting: Bool {
        if #available(iOS 27.0, macOS 27.0, visionOS 27.0, *) {
            #if DEBUG
            if VoiceCommandController.previewState != nil { return true }
            #endif
            return SpeechRecognizer.isSupported || devices.contains(where: \.isAppleTV)
        }
        return false
    }

    private var showsAdvancedSection: Bool {
        #if os(macOS)
        true
        #else
        !hiddenDevices.isEmpty
        #endif
    }

    @ViewBuilder
    private var voiceSearchRows: some View {
        HStack(spacing: 8) {
            Text(
                "Enable voice search",
                comment: "Label on a settings toggle that enables or disables voice search"
            )
            Spacer(minLength: 8)
            Button {
                withAnimation {
                    showVoiceSearchInfo.toggle()
                }
            } label: {
                Image(systemName: showVoiceSearchInfo ? "info.circle.fill" : "info.circle")
                    .font(.body)
                    .foregroundStyle(showVoiceSearchInfo ? Color.accentColor : Color.secondary)
                    #if os(iOS)
                    .frame(minWidth: 32, minHeight: 32)
                    #endif
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(
                String(
                    localized: "About voice search",
                    comment: "Accessibility label for the info button next to Enable voice search"
                )
            )
            Toggle(
                String(
                    localized: "Enable voice search",
                    comment: "Label on a settings toggle that enables or disables voice search"
                ),
                isOn: $voiceSearchEnabled
            )
            .labelsHidden()
        }

        if showVoiceSearchInfo {
            VoiceSearchInfoBox(
                openCommandLineTool: {
                    #if os(macOS)
                    path.append(NavigationDestination.commandLineToolDestination)
                    #endif
                }
            )
        }
    }

    @ViewBuilder
    private var advancedSection: some View {
        Section(String(localized: "Advanced", comment: "Settings section label for advanced tools and options")) {
#if os(macOS)
            NavigationLink(value: NavigationDestination.commandLineToolDestination) {
                HStack {
                    Label {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(
                                "Command line tool",
                                comment: "Label on a settings row that opens command line tool installation and usage instructions"
                            )
                            Text(
                                "Install and use the roam CLI from Terminal",
                                comment: "Subtitle under the command line tool settings row"
                            )
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        }
                    } icon: {
                        Image(systemName: "terminal")
                    }
                    Spacer()
                }
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
            .buttonStyle(.plain)
#endif

            if !hiddenDevices.isEmpty {
                DisclosureGroup {
                    List {
                        ForEach(hiddenDevices, id: \.id) { device in
                            HiddenDeviceListItem(device: device)
                        }
                        .onDelete { indexSet in
                            let ids = indexSet.compactMap { hiddenDevices[safe: $0]?.id }
                            deletingIds.formUnion(ids)
                            Task {
                                for id in ids {
                                    do {
                                        try await RoamDataHandler.shared.deleteDevice(id: id)
                                    } catch {
                                        Log.userInteraction.error("Error deleting device \(error, privacy: .public)")
                                        deletingIds.subtract(ids)
                                        deviceError = error
                                        return
                                    }
                                }
                            }
                        }
                    }
                } label: {
                    Label("Hidden Devices", systemImage: "eye.slash")
                }
                .disclosureGroupStyle(StandardDisclosureGroupStyle())
            }
        }
    }
#endif

#if os(iOS)
    private var touchPadLegendKinds: [DeviceKind] {
        let kinds = [DeviceKind.roku, .appleTV].filter { kind in devices.contains { $0.kind == kind } }
        return kinds.isEmpty ? [.roku] : kinds
    }

    @ViewBuilder
    private var touchPadRows: some View {
        HStack(spacing: 8) {
            Text(
                "Use touch pad instead of buttons",
                comment: "Label on a settings toggle that replaces the remote's buttons with a gesture surface"
            )
            Spacer(minLength: 8)
            if touchPadEnabled {
                Button {
                    showingTouchPadLegend = true
                } label: {
                    Image(systemName: "info.circle")
                        .font(.body)
                        .foregroundStyle(.tint)
                        .frame(minWidth: 32, minHeight: 32)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(
                    String(
                        localized: "Touch pad gestures",
                        comment: "Accessibility label for the info button that opens the touch pad gesture guide"
                    )
                )
                .transition(.opacity.combined(with: .scale(scale: 0.85)))
            }
            Toggle(
                String(
                    localized: "Use touch pad instead of buttons",
                    comment: "Label on a settings toggle that replaces the remote's buttons with a gesture surface"
                ),
                isOn: $touchPadEnabled.animation()
            )
            .labelsHidden()
        }
        .sheet(isPresented: $showingTouchPadLegend) {
            TouchPadLegendSheet(kinds: touchPadLegendKinds)
        }
    }
#endif

    @ViewBuilder
    var addDeviceButton: some View {
        Button(String(localized: "Add a device manually", comment: "Label on a button to add a device"), systemImage: "plus") {
            #if os(watchOS)
            showingAddDeviceSheet = true
            #else
            appDelegate.navigationPath.showAddDevice = true
            #endif
        }
        #if !os(watchOS) && !WIDGET
        .customKeyboardShortcut(.addDevice)
        #endif
    }
}

struct MacSettings: View {
    @State var navPath: [NavigationDestination] = []
    var body: some View {
        SettingsNavigationWrapper(path: $navPath, showsMacSettingsControls: true) {
            SettingsView(path: $navPath, destination: .global)
        }
        .frame(minWidth: 300)
    }
}

#if DEBUG
#Preview(
    "Device List",
    traits: .sampleData, .fixedLayout(width: 400, height: 300)
) {
    @Previewable @State var path: [NavigationDestination] = []
    return SettingsView(path: $path, destination: .global)
}
#endif
