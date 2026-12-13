#if DEBUG
import SwiftUI
#if !os(watchOS)
import RoamAppleTV
#endif

enum PreviewHousehold: String, CaseIterable {
    case roku, apple, mixed

    var devices: [Device] {
        var roku = getTestingDevices()[0]
        roku.location = "http://192.0.2.10:8060/"
        roku.modelName = "Roku TV"
        roku.isTV = true
        roku.lastOnlineAt = .now
        let apple = Device(
            name: "Bedroom Apple TV", location: Device.companionLocation(host: "192.0.2.11", port: 49152),
            udn: Device.appleTVUDN(serviceID: "preview"), kind: .appleTV,
            lastSelectedAt: .distantPast, lastOnlineAt: .now,
            vendorName: "Apple", modelName: "Apple TV 4K"
        )
        switch self {
        case .roku: return [roku]
        case .apple: return [apple]
        case .mixed: return [roku, apple]
        }
    }
}

enum PreviewPage: String, CaseIterable {
    case home, remote, apps, settings, debugging, device, add, messages, about
    #if os(watchOS)
    case controls, picker, limited, help, empty, watch
    #else
    case edit, shortcuts, tips, audio, pairing, picker, card
    #if os(macOS)
    case cli, menu, info, compact, standard, wide

    var windowSize: CGSize {
        switch self {
        case .compact: CGSize(width: 600, height: 640)
        case .standard, .home, .remote: CGSize(width: 760, height: 680)
        case .wide: CGSize(width: 1100, height: 900)
        default: CGSize(width: 640, height: 740)
        }
    }
    #else
    case keyboard
    #if os(iOS)
    case icons, gestures, touchpad, pager, sidebar
    #endif
    #endif
    #endif
}

struct PreviewCatalog: View {
    let page: PreviewPage
    let devices: [Device]
    @State private var path: [NavigationDestination] = []
    #if os(watchOS)
    @StateObject private var delegate = RoamWatchAppDelegate()
    #else
    @StateObject private var delegate = RoamAppDelegate()
    #endif

    var body: some View {
        content(devices[0])
            .environmentObject(delegate)
            .customAccentColorTint()
            #if os(macOS)
            .frame(width: page.windowSize.width, height: page.windowSize.height)
            #endif
            #if !os(watchOS)
            .onAppear { delegate.ecpMonitor.setDevice(devices.first) }
            #endif
    }

    @ViewBuilder
    private func content(_ device: Device) -> some View {
        switch page {
        case .settings, .debugging:
            #if os(watchOS)
            SettingsView(path: $path, destination: page == .settings ? .global : .debugging)
            #else
            SettingsNavigationWrapper(path: $path) {
                SettingsView(path: $path, destination: page == .settings ? .global : .debugging)
            }
            #endif
        #if os(watchOS)
        // An extra navigation stack around a watchOS form can crash the canvas during layout.
        case .device: DeviceDetailView(deviceId: device.id) {}
        case .add: AddDeviceFlow()
        case .messages: MessageView()
        case .about: AboutView()
        #else
        case .device:
            NavigationStack { DeviceDetailView(deviceId: device.id) {} }
        case .add: NavigationStack { AddDeviceFlow() }
        case .messages: NavigationStack { MessageView() }
        case .about: NavigationStack { AboutView() }
        #endif
        #if os(watchOS)
        case .home: WatchAppView(navigationPath: $path)
        case .remote: ButtonGridView(device: device, controls: DPAD)
        case .controls: ButtonGridView(device: device, controls: CONTROLS)
        case .apps: AppListViewWrapper(device: device)
        case .picker: DevicePicker(device: device, showingPicker: .constant(true))
        case .limited: ControlLimitedCard(device: device)
        case .help: ControlLimitedHelp(device: device)
        case .empty: WatchEmptyStateView(onAddManually: {})
        case .watch: WatchOSNote()
        #else
        case .home: RemoteView()
        case .apps: AppLinksView(deviceId: device.id, rows: 3) { _ in }.padding()
        case .card: DeviceSidebarCard(deviceId: device.id).padding()
        case .edit: EditDeviceSheet(deviceIdToEdit: .constant(device.id))
        case .shortcuts: NavigationStack { KeyboardShortcutPanel() }
        case .tips: NavigationStack { TipJarView() }
        case .audio:
            AudioSyncSheet(deviceId: device.id, deviceName: device.name, device: device, isHeadphonesActive: true)
        case .pairing:
            AppleTVPairingSheet(service: AppleTVService(
                id: "preview", name: "Bedroom Apple TV", host: "192.0.2.11", port: 49152, model: "Apple TV 4K"
            )) { _ in }
        case .picker: DevicePicker(device: device)
        #if os(macOS)
        case .compact, .standard, .wide: RemoteView()
        case .remote: RemoteViewContained()
        case .menu: RemoteViewContained(isInMenuBar: true)
        case .cli: CommandLineToolView()
        case .info: ExternalAboutView()
        #else
        case .remote, .keyboard:
            NavigationStack {
                RemoteViewContained(device: device, externalShowKeyboard: .constant(page == .keyboard))
            }
        #if os(iOS)
        case .icons: NavigationStack { AppIconPickerView() }
        case .gestures: TouchPadLegendSheet(kinds: devices.map(\.kind))
        case .touchpad:
            NavigationStack {
                RemoteViewContained(device: device)
                    .defaultAppStorage(Self.touchDefaults)
            }
        case .pager, .sidebar:
            PhoneDeviceDetailPager(selectedDeviceId: .constant(device.id), allDeviceIds: devices.map(\.id),
                                   unreadMessages: 1, layout: page == .pager ? .pager : .sidebar, onScan: {})
        #endif
        #endif
        #endif
        }
    }

    #if os(iOS)
    private static let touchDefaults: UserDefaults = {
        let defaults = UserDefaults(suiteName: "RoamPreviewTouchPad")!
        defaults.set(true, forKey: UserDefaultKeys.touchPadCoachShown)
        defaults.set(true, forKey: UserDefaultKeys.touchPadEnabled)
        return defaults
    }()
    #endif
}

private protocol PreviewScenario {
    static var household: PreviewHousehold { get }
}

private enum RokuScenario: PreviewScenario { static let household = PreviewHousehold.roku }
private enum AppleScenario: PreviewScenario { static let household = PreviewHousehold.apple }
private enum MixedScenario: PreviewScenario { static let household = PreviewHousehold.mixed }

private struct HouseholdModifier<Scenario: PreviewScenario>: PreviewModifier {
    static func makeSharedContext() async throws -> PreviewSnapshot {
        try await Scenario.household.snapshot()
    }

    func body(content: Content, context: PreviewSnapshot) -> some View {
        // Xcode caches one context per modifier type across group selections.
        PreviewSnapshot.current = context
        return content
    }
}

private extension PreviewHousehold {
    func snapshot() async throws -> PreviewSnapshot {
        let snapshot = try await RoamDataHandler.shared.loadTestDataForPreview(devices)
        for app in snapshot.apps.values.joined() {
            if let url = app.iconURL {
                _ = try? await loadThumbnailForUrl(url, maxSize: 100)
            }
        }
        return snapshot
    }
}

@available(iOS 26, macOS 27, watchOS 26, visionOS 26, *)
#Preview("Roku", traits: .modifier(HouseholdModifier<RokuScenario>()), arguments: PreviewPage.allCases) { page in
    PreviewCatalog(page: page, devices: RokuScenario.household.devices)
}

@available(iOS 26, macOS 27, watchOS 26, visionOS 26, *)
#Preview("Apple TV", traits: .modifier(HouseholdModifier<AppleScenario>()), arguments: PreviewPage.allCases) { page in
    PreviewCatalog(page: page, devices: AppleScenario.household.devices)
}

@available(iOS 26, macOS 27, watchOS 26, visionOS 26, *)
#Preview("Mixed", traits: .modifier(HouseholdModifier<MixedScenario>()), arguments: PreviewPage.allCases) { page in
    PreviewCatalog(page: page, devices: MixedScenario.household.devices)
}

#if os(visionOS)
import UIKit

// The visionOS canvas hosts a Reality scene. RenderPreview can't export it as a static image.
#Preview("Vision snapshots") {
    VisionCanvas()
}

private struct VisionCanvas: UIViewControllerRepresentable {
    struct Request: Decodable {
        let id: UUID
        let page: String
        let fixture: String
        let theme: String?
    }

    func makeUIViewController(context: Context) -> CanvasController { CanvasController() }
    func updateUIViewController(_ controller: CanvasController, context: Context) {}

    final class CanvasController: UIViewController {
        private var previewWindow: UIWindow?
        private var listener: Timer?
        private var activeRequest: UUID?

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            guard runningInPreview else { return }
            listener?.invalidate()
            listener = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] timer in
                guard let self else {
                    timer.invalidate()
                    return
                }
                MainActor.assumeIsolated { self.checkRequest() }
            }
        }

        override func viewDidDisappear(_ animated: Bool) {
            super.viewDidDisappear(animated)
            listener?.invalidate()
            listener = nil
        }

        private func checkRequest() {
            let directory = URL.temporaryDirectory
            let input = directory.appending(path: "roam-request.json")
            guard let data = try? Data(contentsOf: input),
                  let request = try? JSONDecoder().decode(Request.self, from: data),
                  request.id != activeRequest,
                  let page = PreviewPage(rawValue: request.page),
                  let household = PreviewHousehold(rawValue: request.fixture) else { return }
            activeRequest = request.id
            Task {
                do {
                    PreviewSnapshot.current = try await household.snapshot()
                    try await show(page, household: household, request: request)
                } catch {
                    let url = directory.appending(path: "roam-\(request.id).error")
                    try? String(describing: error).write(to: url, atomically: true, encoding: .utf8)
                }
            }
        }

        private func show(_ page: PreviewPage, household: PreviewHousehold, request: Request) async throws {
            guard let scene = view.window?.windowScene else { return }
            // Navigation containers need a visible window to lay out in a hosted Reality scene.
            let window = previewWindow ?? UIWindow(windowScene: scene)
            previewWindow = window
            let content = PreviewCatalog(page: page, devices: household.devices)
            let host = UIHostingController(rootView: content)
            window.overrideUserInterfaceStyle = request.theme == "light" ? .light : .dark
            window.rootViewController = host
            window.makeKeyAndVisible()
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(550))
            guard activeRequest == request.id else { return }
            try capture(window, request: request)
        }

        private func capture(_ window: UIWindow, request: Request) throws {
            // Layer rendering can shift scaled SF Symbols on visionOS.
            var complete = false
            let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
                complete = window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
            }
            let url = URL.temporaryDirectory.appending(path: "roam-\(request.id).png")
            guard complete, let png = image.pngData() else { throw CocoaError(.fileWriteUnknown) }
            try png.write(to: url, options: .atomic)
        }
    }
}
#endif
#endif
