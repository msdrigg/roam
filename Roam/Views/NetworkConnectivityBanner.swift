import SwiftUI
#if !os(watchOS) && !os(macOS)
    import UIKit
#endif

struct NetworkConnectivityBanner: View {
    /// The TV this screen controls, for the other-network and VPN warnings.
    var device: Device?

    @Environment(\.openURL) private var openURL
#if os(watchOS)
    @EnvironmentObject private var appDelegate: RoamWatchAppDelegate
#else
    @EnvironmentObject private var appDelegate: RoamAppDelegate
#endif
    @ObservedObject private var databaseStatus = DatabaseStatusMonitor.shared

    private var networkMonitor: NetworkMonitor {
        self.appDelegate.networkMonitor
    }

#if !os(watchOS)
    private var ecpSessionState: ECPMonitor {
        appDelegate.ecpMonitor
    }

    private var ecpSession: ECPWebsocketClient? {
        appDelegate.ecpMonitor.ecpClient
    }
#endif

    @AppStorage(UserDefaultKeys.networkPermissionBannerDismissed) private var networkPermissionBannerDismissed: Bool = false
    @AppStorage(UserDefaultKeys.networkExpensiveBannerDismissed) private var networkExpensiveBannerDismissed: Bool = false
    @AppStorage(UserDefaultKeys.localNetworkPermissionGranted) private var localNetworkPermissionGranted: Bool = false

    var body: some View {
        VStack(spacing: 0) {
            databaseBody
            mainBody
        }
            .onAppear {
                networkPermissionBannerDismissed = false
            }
    }

    var authMethodUnsupported: Bool {
        #if !os(watchOS)
        !connectedForSure && self.ecpSessionState.authMethodUnsupported
        #else
        false
        #endif
    }

    /// Only the screen's own TV gets the other-network warning; without one, a VPN alone is enough.
    var presence: DevicePresence? {
        if let device {
            return DeviceLivenessMonitor.shared.presence(device)
        }
        return DeviceLivenessMonitor.shared.localNetwork.vpnActive ? .vpn : nil
    }

    var connectedForSure: Bool {
        #if !os(watchOS)
        self.ecpSessionState.status == .connected
        #else
        false
        #endif
    }

    @ViewBuilder
    var databaseBody: some View {
        if let issue = databaseStatus.issue {
            NotificationBanner(
                message: issue.message,
                onClick: issue.isRetryable && issue.isVolatile ? {
                    Task {
                        await RoamDataHandler.shared.retryOpeningPersistentDatabase()
                    }
                } : nil,
                level: issue.kind == .corrupt ? .error : .warning
            )
            .padding(.bottom, 8)
        }
    }

    @ViewBuilder
    var mainBody: some View {
        // Suppress all connectivity / permission warning banners under any UI
        // test - they otherwise clutter marketing captures with simulator-
        // environment noise (no Wi-Fi, no Local Network permission). This
        // covers both the "ScreenScanning" empty-state launch (carries only
        // -DataTesting) and the screenshot-mode launch (-ScreenshotTesting).
        if inUITestingContext() {
            EmptyView()
        } else if authMethodUnsupported {
            NotificationBanner(message: String(
                localized: "This TV's software no longer accepts the sign-in method that third-party remote apps like Roam use, so Roam can't control it.",
                comment: "Error banner when a Roku refuses Roam's sign-in and no longer offers the client-id method"
            ), level: .error)
            .padding(.bottom, 8)
        } else if !connectedForSure {
            if networkMonitor.networkConnection == .none {
                NotificationBanner(message: String(
                    localized: "No network connection",
                    comment: "Warning indicator message that there is no network connection")
                )
                .padding(.bottom, 8)
            } else if networkMonitor.networkConnection == .remote || networkMonitor.networkConnection == .other {
                NotificationBanner(message: String(
                    localized: "No WiFi connection detected",
                    comment: "Warning indicator message that there is no WiFi network connection"
                ), level: .warning)
                .padding(.bottom, 8)
            } else if networkMonitor.networkConnection == .expensiveLocal && !self.networkExpensiveBannerDismissed {
                NotificationBanner(message: String(
                    localized: "No valid WiFi connection detected. You may be connected to a hotspot instead of your home WiFi network",
                    comment: "Warning indicator message that there is no WiFi network connection"
                ), onDismiss: {
                    self.networkExpensiveBannerDismissed = true
                }, level: .warning)
                .padding(.bottom, 8)
            } else if case let .otherNetwork(lastNetwork) = presence {
                NotificationBanner(message: lastNetwork.map {
                    String(
                        localized: "This TV isn't on your current WiFi network. It was last seen on \($0).",
                        comment: "Warning banner when the TV was last seen on a different WiFi network, with that network's name"
                    )
                } ?? String(
                    localized: "This TV isn't on your current network.",
                    comment: "Warning banner when the TV was last seen on a different network"
                ), level: .warning)
                .padding(.bottom, 8)
            } else if presence == .vpn {
                NotificationBanner(message: String(
                    localized: "A VPN is on, which can stop Roam from reaching your TV. Turn it off or allow local network access in the VPN app.",
                    comment: "Warning banner when the TV can't be reached while a VPN is on"
                ), level: .warning)
                .padding(.bottom, 8)
            } else if self.localNetworkPermissionGranted == false && !self.networkPermissionBannerDismissed {
#if os(macOS)
                NotificationBanner(message: String(
                    localized: "Local network permission may not be granted. Please open System Settings and navigate to Privacy and Security -> Local Network and enable access for Roam",
                    comment: "Warning indicator message that there is no local network permission"
                ), onClick: {
                    if let url = URL(
                        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork"
                    ) {
                        openURL(url)
                    }
                }, onDismiss: {
                    self.networkPermissionBannerDismissed = true
                })
                .padding(.bottom, 8)
#elseif !os(watchOS)
                NotificationBanner(message: String(
                    localized:
                        "Local network permission may not be granted. Please navigate to System Settings -> Apps -> Roam and enable Local Network",
                    comment: "Warning indicator message that there is no local network permission"
                ), onClick: {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        openURL(url)
                    }
                }, onDismiss: {
                    self.networkPermissionBannerDismissed = true
                })
                .padding(.bottom, 8)
#endif
            }
        }
    }
}
