import ImageIO
import SwiftUI
import TipKit
import WatchConnectivity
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

enum WatchPage: Hashable {
    case status, dpad, controls, apps
}

struct WatchAppView: View {
    @State private var scanningActor: DeviceDiscoveryActor!

    @EnvironmentObject private var appDelegate: RoamWatchAppDelegate
    @State private var primaryDeviceLoader = PrimaryDeviceLoader(
        dataHandler: RoamDataHandler.shared)
    @State private var showDeviceList: Bool = false
    @State private var showingAddDeviceSheet: Bool = false
    @State private var page = WatchPage.dpad
    @ObservedObject private var databaseStatus = DatabaseStatusMonitor.shared

    @Binding var navigationPath: [NavigationDestination]

    @AppStorage(UserDefaultKeys.shouldScanIPRangeAutomatically) private var scanIpAutomatically:
        Bool = true
    @AppStorage(UserDefaultKeys.watchPrivateListeningEnabled) private var privateListeningEnabled = false
    @State private var relaySupported: Bool?

    private var runningInPreview: Bool {
        ProcessInfo.processInfo.environment["XCODE_RUNNING_FOR_PREVIEWS"] == "1"
    }

    private var selectedDevice: Device? {
        primaryDeviceLoader.device
    }

    @MainActor
    var mainBody: some View {
        SettingsNavigationWrapper(path: $navigationPath) {
            TabView(selection: $page) {
                if selectedDevice == nil {
                    WatchEmptyStateView(onAddManually: { showingAddDeviceSheet = true })
                        .tag(WatchPage.status)
                } else if databaseStatus.issue != nil {
                    // Only a database problem can fill this page now that the
                    // watch has no network-path banner; otherwise it was blank.
                    NetworkConnectivityBanner()
                        .tag(WatchPage.status)
                } else if let selectedDevice, controlRestriction.needsFix(selectedDevice.id) {
                    ControlLimitedCard(device: selectedDevice)
                        .tag(WatchPage.status)
                }

                ButtonGridView(device: selectedDevice, controls: DPAD)
                    .disabled(selectedDevice == nil)
                    .tag(WatchPage.dpad)

                ButtonGridView(device: selectedDevice, controls: CONTROLS)
                    .disabled(selectedDevice == nil)
                    .tag(WatchPage.controls)

                if let device = selectedDevice {
                    AppListViewWrapper(device: device)
                        .tag(WatchPage.apps)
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
                if showsPrivateListening {
                    ToolbarItem(id: "private-listening", placement: .topBarTrailing) {
                        PrivateListeningButton(device: selectedDevice)
                    }
                }
            }
            .tabViewStyle(.verticalPage)
            .onAppear {
                scanningActor = DeviceDiscoveryActor()
            }
            .onChange(of: selectedDevice?.id) {
                appDelegate.privateListening.stop()
            }
            .task(id: RelayCheckKey(
                deviceId: selectedDevice?.id,
                enabled: privateListeningEnabled,
                phoneReachable: controlRestriction.phoneReachable
            )) {
                await checkRelaySupport()
            }
            .onChange(of: showsPrivateListening) { _, shows in
                if !shows {
                    appDelegate.privateListening.stop()
                }
            }
            // The remote is the landing page; the status page sits above it.
            .onChange(of: selectedDevice == nil, initial: true) { _, noDevice in
                page = noDevice ? .status : .dpad
            }
            .onChange(of: controlRestriction.needsFix(selectedDevice?.id), initial: true) { _, needsFix in
                Log.watch.notice("Limited-control card \(needsFix ? "shown" : "hidden", privacy: .public)")
                if needsFix, let selectedDevice {
                    controlRestriction.promptOnce(selectedDevice)
                }
            }
            .onChange(of: hasStatusPage) { _, hasStatusPage in
                if !hasStatusPage, page == .status {
                    page = .dpad
                }
            }
            .customAccentColorTint()
        }
        .sheet(item: helpDevice) { device in
            NavigationStack {
                ControlLimitedHelp(device: device)
            }
            .customAccentColorTint()
        }
    }

    private var showsPrivateListening: Bool {
        privateListeningEnabled && selectedDevice?.supportsPrivateListening == true && relaySupported == true
    }

    private struct RelayCheckKey: Equatable {
        let deviceId: String?
        let enabled: Bool
        let phoneReachable: Bool
    }

    private func checkRelaySupport() async {
        guard let device = selectedDevice else {
            relaySupported = nil
            return
        }
        relaySupported = WatchRelaySupport.cached(device.id)
        guard privateListeningEnabled, device.supportsPrivateListening == true, WatchRelaySupport.isStale(device.id),
              let supported = await WatchConnectivity.shared.checkAudioRelaySupport(deviceId: device.id, location: device.location),
              !Task.isCancelled
        else { return }
        WatchRelaySupport.record(device.id, supported: supported)
        relaySupported = supported
    }

    private var hasStatusPage: Bool {
        selectedDevice == nil || databaseStatus.issue != nil || controlRestriction.needsFix(selectedDevice?.id)
    }

    private var controlRestriction: WatchControlRestriction {
        appDelegate.controlRestriction
    }

    private var helpDevice: Binding<Device?> {
        Binding(
            get: { controlRestriction.helpDevice },
            set: { controlRestriction.helpDevice = $0 }
        )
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
                            await WatchConnectivity.shared.fetchIconsFromPhone(device: selectedDevice)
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
        .alertingError(message: String(localized: "Headphones Mode Failed", comment: "Alert title on Apple Watch when headphones mode fails"), error: error)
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

// MARK: - Restricted control

/// Which TVs have refused the watch's direct HTTP ECP, read from the router's
/// restriction memory so the UI follows the 403s the router records. A TV the
/// watch has since failed to reach is treated as offline, not limited.
@MainActor @Observable
final class WatchControlRestriction {
    var helpDevice: Device?
    private(set) var phoneReachable = WCSession.default.isReachable

    private var revision = 0
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    private static let promptedPrefix = "ecp-restriction-prompted:"

    init() {
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.revision += 1 }
            },
            center.addObserver(forName: WatchConnectivity.reachabilityChanged, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.phoneReachable = WCSession.default.isReachable }
            },
        ]
    }

    /// Phone reachability flaps every few seconds while the phone app is in
    /// the background, so it does not gate the card. A refusal older than the
    /// router's reprobe window is not shown either: a limited TV that is on
    /// refreshes it with every refused query.
    func needsFix(_ deviceId: String?) -> Bool {
        _ = revision
        guard let deviceId else { return false }
        let router = WatchECPRelay.router
        return router.isRestricted(deviceId) && router.memory.isCurrentlyRestricted(deviceId)
    }

    /// Shows the fix-it sheet the first time a TV is found restricted.
    func promptOnce(_ device: Device) {
        let key = Self.promptedPrefix + device.id
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        UserDefaults.standard.set(true, forKey: key)
        helpDevice = device
    }

    func markFixed(_ deviceId: String) {
        WatchECPRelay.router.memory.clear(deviceId)
        UserDefaults.standard.removeObject(forKey: Self.promptedPrefix + deviceId)
    }

    func markStillRestricted(_ deviceId: String) {
        WatchECPRelay.router.memory.markRestricted(deviceId, at: Date())
    }
}

/// The page above the remote while a TV limits control by mobile apps.
struct ControlLimitedCard: View {
    let device: Device
    @EnvironmentObject private var appDelegate: RoamWatchAppDelegate

    var body: some View {
        ScrollView {
            VStack(spacing: 8) {
                Image(systemName: "lock.shield.fill")
                    .font(.system(size: 34))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(.orange)
                Text("Watch control is limited", comment: "Title of the watch card shown when the TV refuses direct control")
                    .font(.headline)
                    .multilineTextAlignment(.center)
                Text(
                    "\(device.name) only takes commands your iPhone passes along.",
                    comment: "Body of the watch card shown when the TV refuses direct control. The argument is the TV's name"
                )
                .font(.footnote)
                .foregroundStyle(Color.secondary)
                .multilineTextAlignment(.center)
                Button {
                    appDelegate.controlRestriction.helpDevice = device
                } label: {
                    Label(String(localized: "Fix It", comment: "Button opening the steps to allow watch control"), systemImage: "wrench.and.screwdriver.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .tint(.orange)
                .padding(.top, 4)
            }
            .padding(.horizontal, 4)
        }
    }
}

/// Explains how to set the TV's "Network access" so the watch can send plain
/// HTTP ECP without the phone, then checks whether it worked.
struct ControlLimitedHelp: View {
    let device: Device

    private enum Check: Equatable {
        case idle, checking, fixed, stillLimited, unreachable
    }

    @EnvironmentObject private var appDelegate: RoamWatchAppDelegate
    @Environment(\.dismiss) private var dismiss
    @State private var check = Check.idle

    var body: some View {
        ScrollView {
            if check == .fixed {
                fixed
            } else {
                steps
                    .padding(.horizontal, 4)
            }
        }
        .navigationTitle(Text("Watch Control", comment: "Title of the screen explaining how to allow watch control"))
        .sensoryFeedback(.success, trigger: check == .fixed)
    }

    private var steps: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "lock.shield.fill")
                    .font(.title2)
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(.orange)
                Text("Let your watch talk to the TV", comment: "Heading of the watch control help screen")
                    .font(.headline)
            }
            Text(
                "\(device.name) only accepts apps over a secure connection Apple Watch can't open. Until you change one setting, every press has to go through your iPhone.",
                comment: "Explanation on the watch control help screen. The argument is the TV's name"
            )
            .font(.footnote)
            .foregroundStyle(Color.secondary)

            Text("On your TV", comment: "Header above the steps to change the Roku setting")
                .font(.caption.weight(.semibold))
                .foregroundStyle(Color.secondary)
                .textCase(.uppercase)
                .padding(.top, 4)

            VStack(spacing: 6) {
                ControlLimitedStep(number: 1, systemImage: "house.fill", text: "Press **Home** on the Roku remote")
                ControlLimitedStep(number: 2, systemImage: "gearshape.fill", text: "Open **Settings**, then **System**")
                ControlLimitedStep(number: 3, systemImage: "slider.horizontal.3", text: "Choose **Advanced system settings**")
                ControlLimitedStep(number: 4, systemImage: "iphone.gen3", text: "Open **Control by mobile apps**, then **Network access**")
                ControlLimitedStep(number: 5, systemImage: "checkmark.seal.fill", text: "Select **Default** or **Permissive**")
            }

            checkButton
                .padding(.top, 4)

            if let status = checkStatus {
                Label(status, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundStyle(.orange)
            }

            Text("Until then, Roam on your iPhone sends commands for the watch while it's nearby.", comment: "Footnote on the watch control help screen")
                .font(.caption2)
                .foregroundStyle(Color.secondary)
        }
    }

    private var checkButton: some View {
        Button {
            Task { await runCheck() }
        } label: {
            HStack {
                if check == .checking {
                    ProgressView()
                        .frame(width: 20, height: 20)
                } else {
                    Image(systemName: "arrow.clockwise")
                }
                Text("I Changed It", comment: "Button that checks whether the TV now allows watch control")
            }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent)
        .buttonBorderShape(.capsule)
        .disabled(check == .checking)
    }

    private var checkStatus: String? {
        switch check {
        case .stillLimited:
            String(
                localized: "The TV is still limiting control. Check that Network access isn't set to Limited.",
                comment: "Shown when the TV still refuses direct control after the user said they changed it"
            )
        case .unreachable:
            String(localized: "Couldn't reach the TV. Make sure your watch is on the same Wi-Fi.", comment: "Shown when the watch can't reach the TV while checking its setting")
        case .idle, .checking, .fixed:
            nil
        }
    }

    private var fixed: some View {
        VStack(spacing: 10) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 44))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(.green)
                .symbolEffect(.bounce, value: check)
            Text("All set", comment: "Title shown when the TV now allows watch control")
                .font(.headline)
            Text(
                "Your watch now controls \(device.name) on its own.",
                comment: "Shown when the TV now allows watch control. The argument is the TV's name"
            )
            .font(.footnote)
            .foregroundStyle(Color.secondary)
            .multilineTextAlignment(.center)
            Button {
                dismiss()
            } label: {
                Text("Done", comment: "Button closing the watch control help screen").frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.capsule)
            .tint(.green)
        }
    }

    private func runCheck() async {
        check = .checking
        do {
            // Limited mode refuses `query/apps` with the same 403 as keypresses.
            _ = try await fetchDeviceApps(location: device.location)
            appDelegate.controlRestriction.markFixed(device.id)
            check = .fixed
        } catch let error as APIError where error.isControlBlockedByDevice {
            appDelegate.controlRestriction.markStillRestricted(device.id)
            check = .stillLimited
        } catch {
            Log.connection.notice("Checking watch control failed: \(error, privacy: .public)")
            check = .unreachable
        }
    }
}

private struct ControlLimitedStep: View {
    let number: Int
    let systemImage: String
    let text: LocalizedStringKey

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            Text(number, format: .number)
                .font(.caption.weight(.bold))
                .monospacedDigit()
                .frame(width: 20, height: 20)
                .background(Circle().fill(.tint))
                .foregroundStyle(.black)
            Text(text)
                .font(.footnote)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Image(systemName: systemImage)
                .font(.footnote)
                .foregroundStyle(Color.secondary)
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 8)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(.white.opacity(0.1)))
    }
}

// MARK: - Finding TVs through the iPhone

@MainActor @Observable
final class PhoneDeviceSearch {
    enum Status: Equatable {
        case idle, searching
        case finished(PhoneDiscoveryOutcome)
    }

    private(set) var status = Status.idle

    var isSearching: Bool { status == .searching }

    func start() {
        guard !isSearching else { return }
        status = .searching
        Task {
            status = .finished(await WatchConnectivity.shared.discoverThroughPhone())
        }
    }

    var message: AttributedString? {
        guard case let .finished(outcome) = status else { return nil }
        switch outcome {
        case .phoneUnreachable:
            return AttributedString(localized: "Couldn't reach your iPhone. Keep it nearby with Roam installed.", comment: "Shown when the watch can't ask the iPhone to search for TVs")
        case .finished(known: 0, _):
            return AttributedString(localized: "Your iPhone didn't find a TV. Check it's on the same Wi-Fi as your Roku.", comment: "Shown when the iPhone's search for TVs found nothing")
        case .finished(_, added: 0):
            return AttributedString(localized: "Your TVs are already on this watch.", comment: "Shown when the iPhone's search found only TVs the watch already has")
        case let .finished(_, added):
            return AttributedString(localized: "Added ^[\(added) TV](inflect: true).", comment: "Shown after the iPhone's search added TVs to the watch")
        }
    }

    var succeeded: Bool {
        if case .finished(.finished(_, let added)) = status { return added > 0 }
        return false
    }
}

struct PhoneSearchButton: View {
    let search: PhoneDeviceSearch

    var body: some View {
        Button {
            search.start()
        } label: {
            HStack(spacing: 6) {
                if search.isSearching {
                    ProgressView()
                        .frame(width: 20, height: 20)
                    Text("Searching…", comment: "Button label while the iPhone searches for TVs")
                } else {
                    Image(systemName: "iphone.radiowaves.left.and.right")
                    Text("Search with iPhone", comment: "Button asking the iPhone to search for TVs")
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                }
            }
            .frame(maxWidth: .infinity)
        }
        .disabled(search.isSearching)
        .sensoryFeedback(.success, trigger: search.succeeded) { _, new in new }
        .accessibilityIdentifier("SearchWithIPhoneButton")
    }
}

struct PhoneSearchStatus: View {
    let search: PhoneDeviceSearch

    var body: some View {
        if let message = search.message {
            Text(message)
                .font(.footnote)
                .foregroundStyle(search.succeeded ? Color.green : Color.secondary)
                .multilineTextAlignment(.center)
                .transition(.opacity)
        }
    }
}

/// The first page when the watch has no TV yet.
struct WatchEmptyStateView: View {
    let onAddManually: () -> Void
    @State private var search = PhoneDeviceSearch()

    var body: some View {
        ScrollView {
            VStack(spacing: 8) {
                Image(systemName: "tv.badge.wifi")
                    .font(.system(size: 38))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(.tint)
                    .symbolEffect(.variableColor.iterative, isActive: search.isSearching)
                    .padding(.bottom, 2)
                Text("Add your Roku", comment: "Title of the watch screen shown before any TV is added")
                    .font(.headline)
                Text("Your iPhone can find TVs on your Wi-Fi.", comment: "Subtitle of the watch screen shown before any TV is added")
                    .font(.footnote)
                    .foregroundStyle(Color.secondary)
                    .multilineTextAlignment(.center)

                PhoneSearchButton(search: search)
                    .buttonStyle(.borderedProminent)
                    .padding(.top, 4)
                PhoneSearchStatus(search: search)

                Button(action: onAddManually) {
                    Label(
                        String(localized: "Add a device manually", comment: "Label on a button to open the device setup page"),
                        systemImage: "keyboard"
                    )
                    .lineLimit(2)
                    .minimumScaleFactor(0.8)
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)

                NetworkConnectivityBanner()
            }
            .buttonBorderShape(.capsule)
            .labelStyle(.titleAndIcon)
            .animation(.default, value: search.status)
        }
    }
}
