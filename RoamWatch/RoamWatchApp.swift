import ImageIO
import SwiftUI
import TipKit
import os.log

@main
struct RoamWatch: App {
    @WKApplicationDelegateAdaptor var appDelegate: RoamWatchAppDelegate

    init() {
        // Prunes old run files; nothing else does in the watch's container.
        FileLog.start()
        Log.lifecycle.notice(
            "Getting WatchConnectivity \(String(describing: WatchConnectivity.shared), privacy: .public)"
        )

        // Same reasoning as the iOS app: the tips store is private to this
        // process, so keep it out of the group container.
        try? Tips.configure([
            .displayFrequency(.immediate),
            .datastoreLocation(.applicationDefault),
        ])

        // The database is in the group container and does need the assertion.
        // On watchOS this is still the expiring-activity flavour, which parks a
        // Dispatch worker -- one per launch is affordable. The initialization
        // runs either way; it is never skipped for want of an assertion.
        let dontKillAssertion = QRunInBackgroundAssertion(name: "roam-launch-database-init")
        defer { dontKillAssertion.release() }
        RoamDataHandler.initializeSharedAtLaunch()
        migrateOffSwiftData()
    }

    private var navigationPath: Binding<[NavigationDestination]> {
        return Binding(
            get: { appDelegate.navigationPath.navigationPath },
            set: {
                appDelegate.navigationPath.navigationPath = $0
            }
        )
    }

    var body: some Scene {
        WindowGroup {
            WatchAppView(navigationPath: navigationPath)

        }
    }
}

let DPAD: [[RemoteButton?]] = [
    [
        .back, .up, .power,
    ],
    [
        .left, .select, .right,
    ],
    [
        .volumeDown, .down, .volumeUp,
    ],
]

let CONTROLS: [[RemoteButton?]] = [
    [
        .instantReplay, .home, .options,
    ],
    [
        .rewind, .playPause, .fastForward,
    ],
    [
        .volumeDown, .mute, .volumeUp,
    ],
]

struct WatchAppView: View {
    @State private var scanningActor: DeviceDiscoveryActor!

    @EnvironmentObject private var appDelegate: RoamWatchAppDelegate
    @State private var primaryDeviceLoader = PrimaryDeviceLoader(
        dataHandler: RoamDataHandler.shared)
    @State private var showDeviceList: Bool = false
    @State private var showingAddDeviceSheet: Bool = false
    @ObservedObject private var databaseStatus = DatabaseStatusMonitor.shared

    @Binding var navigationPath: [NavigationDestination]

    @AppStorage(UserDefaultKeys.shouldScanIPRangeAutomatically) private var scanIpAutomatically:
        Bool = true

    private var runningInPreview: Bool {
        ProcessInfo.processInfo.environment["XCODE_RUNNING_FOR_PREVIEWS"] == "1"
    }

    private var selectedDevice: Device? {
        primaryDeviceLoader.device
    }

    @MainActor
    var mainBody: some View {
        SettingsNavigationWrapper(path: $navigationPath) {
            TabView {
                if selectedDevice == nil {
                    VStack {
                        Button(
                            action: {
                                showingAddDeviceSheet = true
                            },
                            label: {
                                Label(
                                    String(
                                        localized: "Add a device manually",
                                        comment: "Label on a button to open the device setup page"),
                                    systemImage: "plus"
                                )
                                .lineLimit(3)
                                .minimumScaleFactor(0.8)
                                .frame(maxWidth: .infinity)
                            })
                        NetworkConnectivityBanner()
                        Spacer()
                    }
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(.roundedRectangle)
                    .labelStyle(.titleAndIcon)
                } else if databaseStatus.issue != nil {
                    // Only a database problem can fill this page now that the
                    // watch has no network-path banner; otherwise it was blank.
                    NetworkConnectivityBanner()
                }

                ButtonGridView(device: selectedDevice, controls: DPAD)
                    .disabled(selectedDevice == nil)

                ButtonGridView(device: selectedDevice, controls: CONTROLS)
                    .disabled(selectedDevice == nil)

                if let device = selectedDevice {
                    AppListViewWrapper(device: device)
                }
            }
            .sheet(isPresented: $showingAddDeviceSheet) {
                NavigationStack {
                    AddDeviceFlow()
                }
            }
            .accessibilityIdentifier("MainTabView")
            .navigationTitle(selectedDevice?.name ?? String(localized: "No device"))
            .toolbar(id: "watch") {
                ToolbarItem(id: "device-picker", placement: .topBarLeading) {
                    DevicePicker(
                        device: selectedDevice,
                        showingPicker: $showDeviceList
                    )
                    .font(.body)
                }
                ToolbarItem(id: "private-listening", placement: .topBarTrailing) {
                    PrivateListeningButton(device: selectedDevice)
                }
            }
            .tabViewStyle(.verticalPage)
            .onAppear {
                scanningActor = DeviceDiscoveryActor()
            }
            .onChange(of: selectedDevice?.id) {
                appDelegate.privateListening.stop()
            }
            .customAccentColorTint()
        }
    }

    var body: some View {
        if runningInPreview {
            mainBody
        } else {
            mainBody
                .task(id: selectedDevice?.id, priority: .medium) {
                    for await _ in exponentialBackoff(min: 30, max: 3600) {
                        if let selectedDevice {
                            Log.connection
                                .info(
                                    "Refreshing device \(selectedDevice.location, privacy: .public) after backoff"
                                )
                            if Task.isCancelled {
                                return
                            }
                            let handler = try? RoamDataHandler.sharedChecked()
                            await handler?.refreshDevice(
                                client: WatchOSRefreshClient(
                                    id: selectedDevice.id, location: selectedDevice.location))
                        } else {
                            Log.connection.info("No selected device to refresh")
                            return
                        }
                    }
                }
        }
    }
}

struct PrivateListeningButton: View {
    let device: Device?

    @EnvironmentObject private var appDelegate: RoamWatchAppDelegate

    private var privateListening: WatchPrivateListening {
        appDelegate.privateListening
    }

    private var error: Binding<Error?> {
        Binding(
            get: { privateListening.error },
            set: { privateListening.error = $0 }
        )
    }

    var body: some View {
        let enabled = privateListening.isEnabled(for: device?.id)
        Button(
            action: { privateListening.toggle(device: device) },
            label: {
                RemoteButton.headphonesMode.label
                    .labelStyle(.iconOnly)
                    .symbolEffect(.pulse, isActive: enabled)
            }
        )
        .disabled(device == nil || device?.supportsDatagram == false)
        .accessibilityIdentifier("PrivateListeningButton")
        .accessibilityAddTraits(enabled ? .isSelected : [])
        .alertingError(message: "Headphones Mode Failed", error: error)
    }
}

struct AppListViewWrapper: View {
    private let device: Device
    @State private var appLoader: DeviceAppsLoader

    init(device: Device) {
        self.device = device
        appLoader = DeviceAppsLoader(deviceId: device.id, dataHandler: RoamDataHandler.shared)
    }

    var body: some View {
        AppListView(
            device: device, apps: appLoader.apps ?? [],
            onClick: { app in
                Task {
                    try? await appLoader.setSelectedApp(app.id)
                }
            })
    }
}

#if DEBUG
    #Preview {
        WatchAppView(
            navigationPath: Binding(
                get: { [] },
                set: { _ in }
            ))
    }
#endif
