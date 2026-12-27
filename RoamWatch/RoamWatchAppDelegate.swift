import WatchKit
import UserNotifications
import Combine
import WatchConnectivity

@MainActor
final class RoamWatchAppDelegate: NSObject, ObservableObject {
    @Published var navigationPath: NavigationManager
    @Published var networkMonitor: NetworkMonitor
    let privateListening = WatchPrivateListening()
    let controlRestriction = WatchControlRestriction()
    private let connectivityTasks = WatchConnectivityBackgroundTasks()

    override init() {
        self.navigationPath = NavigationManager()
        self.networkMonitor = NetworkMonitor()
        super.init()
    }

    func handleTypingNotification() {
        UserDefaults.standard.set(Date.now.timeIntervalSince1970, forKey: UserDefaultKeys.lastSupportTypingTime)
    }

    func refreshMessages(fetchCompletionHandler completionHandler: ((WKBackgroundFetchResult) -> Void)? = nil) {
        Task {
            let refreshResult = await RoamDataHandler.shared.refreshMessagesIfExpectingNewMessages()
            if refreshResult > 0 {
                completionHandler?(.newData)
            } else {
                completionHandler?(.noData)
            }
        }
    }
}

extension RoamWatchAppDelegate: WKApplicationDelegate {
    func handle(_ backgroundTasks: Set<WKRefreshBackgroundTask>) {
        for task in backgroundTasks {
            switch task {
            case let task as WKWatchConnectivityRefreshBackgroundTask:
                connectivityTasks.hold(task)
            case let task as WKSnapshotRefreshBackgroundTask:
                task.setTaskCompleted(
                    restoredDefaultState: false,
                    estimatedSnapshotExpiration: .distantFuture,
                    userInfo: nil
                )
            default:
                task.setTaskCompletedWithSnapshot(false)
            }
        }
    }

    func didReceiveRemoteNotification(
        _ userInfo: [AnyHashable: Any],
        fetchCompletionHandler completionHandler: @escaping (WKBackgroundFetchResult) -> Void
    ) {
        Log.notifications.notice("Received remote notifications \(userInfo, privacy: .public)")
        refreshMessages(fetchCompletionHandler: completionHandler)
        if let aps = userInfo["aps"] as? [String: Any],
           let alert = aps["alert"] as? String,
           alert == "TYPING" {
            Log.notifications.notice("Received TYPING notification")
            handleTypingNotification()
        }

    }

    func didRegisterForRemoteNotifications(withDeviceToken deviceToken: Data) {
        Log.notifications.notice("didRegisterForRemoteNNotification")
        let tokenParts = deviceToken.map { data -> String in
            String(format: "%02.2hhx", data)
        }
        let token = tokenParts.joined()
        Log.notifications.notice("Device Token: \(token, privacy: .public)")

        Task {
            do {
                try await uploadApnsToken(token)
            } catch {
                Log.notifications.error("Error sending apns token to server \(error, privacy: .public)")
            }
            UserDefaults.standard.set(true, forKey: UserDefaultKeys.hasSentFirstMessage)
        }
    }

    func applicationDidFinishLaunching() {
        Log.lifecycle.notice("Did finish launching")
        self.networkMonitor.startMonitoring()

        // The watch widget extension cannot reach the backend itself, so any
        // fatal error it logged is waiting in the shared app group.
        Task {
            await DeferredBackendErrors.drain()
        }

        UNUserNotificationCenter.current().delegate = self

        let hasSentFirstMessage = UserDefaults.standard.bool(forKey: UserDefaultKeys.hasSentFirstMessage)
        if hasSentFirstMessage {
            UserDefaults.standard.setValue(Date.now.timeIntervalSince1970, forKey: UserDefaultKeys.lastApnsRequestTime)
            requestNotificationPermission()
        }

        if UserDefaults.standard.string(forKey: UserDefaultKeys.firstInstallVersion) == nil {
            if let version = Bundle.main.infoDictionary?["CURRENT_PROJECT_VERSION"] as? String {
                UserDefaults.standard.set(version, forKey: UserDefaultKeys.firstInstallVersion)
            }
        }

        #if !WIDGET
        reportAppLaunchAnalytics()
        Task.detached(priority: .utility) { await AudioSessionStore.shared.sendFinished() }
        Task { await AutomatedLogUploader.shared.resumeIfEnabled() }
        Task {
            try? await Task.sleep(for: .seconds(2.5))
            self.refreshMessages()
        }
        #endif
    }

    func didFailToRegisterForRemoteNotificationsWithError(_ error: any Error) {
        Log.notifications.error("Failed to register for remote notifications with Error \(error, privacy: .public)")
    }
}

extension RoamWatchAppDelegate: UNUserNotificationCenterDelegate {
    nonisolated func userNotificationCenter(
        _: UNUserNotificationCenter,
        didReceive _: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        Log.notifications.notice("didReceive notification. Showing Messages...")
        DispatchQueue.main.async {
            self.refreshMessages()
            if self.navigationPath.last != NavigationDestination.messageDestination {
                self.navigationPath.append(NavigationDestination.messageDestination)
            }
        }

        completionHandler()
    }

    nonisolated func userNotificationCenter(
        _: UNUserNotificationCenter,
        willPresent _: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        Log.notifications.notice("willPresent notification. Refreshing...")
        DispatchQueue.main.async {
            self.refreshMessages()
        }
        completionHandler(.badge)
    }
}

/// Holds WatchConnectivity background tasks until the session has delivered
/// everything. watchOS kills the app with 0xc51bad02 if one is still open when
/// its wall-clock allowance runs out.
@MainActor
final class WatchConnectivityBackgroundTasks {
    private var held: Set<WKWatchConnectivityRefreshBackgroundTask> = []
    private var observations: [NSKeyValueObservation] = []

    func hold(_ task: WKWatchConnectivityRefreshBackgroundTask) {
        Log.watch.notice("Holding a WatchConnectivity background task")
        observeSession()
        held.insert(task)
        task.expirationHandler = { [weak self] in
            Task { @MainActor in self?.completeAll(reason: "expiring") }
        }
        completeIfDelivered()
    }

    private func observeSession() {
        guard observations.isEmpty else { return }
        let session = WCSession.default
        observations = [
            session.observe(\.activationState) { [weak self] _, _ in
                Task { @MainActor in self?.completeIfDelivered() }
            },
            session.observe(\.hasContentPending) { [weak self] _, _ in
                Task { @MainActor in self?.completeIfDelivered() }
            },
        ]
    }

    private func completeIfDelivered() {
        let session = WCSession.default
        guard session.activationState == .activated, !session.hasContentPending else { return }
        completeAll(reason: "delivered")
    }

    private func completeAll(reason: String) {
        guard !held.isEmpty else { return }
        Log.watch.notice("Completing \(self.held.count, privacy: .public) WatchConnectivity background tasks: \(reason, privacy: .public)")
        for task in held {
            task.setTaskCompletedWithSnapshot(false)
        }
        held.removeAll()
    }
}
