import os.log
import WatchConnectivity

final class WatchConnectivity: NSObject, WCSessionDelegate, Sendable {
    static let shared = WatchConnectivity()

    override init() {
        super.init()

        if WCSession.isSupported() {
            Log.watch.notice("Activating watchOS WC Receiver")
            let session = WCSession.default
            session.delegate = self
            session.activate()
        } else {
            Log.watch.notice("Cannot activate WC receiver because not supported")
        }
    }

    func session(_: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        Log.watch.notice("Got application context from iphone for \(Array(applicationContext.keys), privacy: .public)")
        handleAddDevices(applicationContext)
    }

    func session(
        _: WCSession,
        didReceiveMessage message: [String: Any],
        replyHandler: @escaping ([String: Any]) -> Void
    ) {
        Log.watch.notice("Got message from iphone for \(Array(message.keys), privacy: .public)")
        handleAddDevices(message)

        replyHandler([:])
    }

    func session(_: WCSession, didReceiveUserInfo userInfo: [String: Any] = [:]) {
        Log.watch.notice("Got user info from iphone for \(Array(userInfo.keys), privacy: .public)")
        handleAddDevices(userInfo)
    }

    static let reachabilityChanged = Notification.Name("RoamPhoneReachabilityChanged")

    func sessionReachabilityDidChange(_ session: WCSession) {
        Log.watch.notice("WCSession reachablilty changed from watchOS to: \(session.isReachable, privacy: .public)")
        NotificationCenter.default.post(name: Self.reachabilityChanged, object: nil)
        // Send message to iphone
        session.sendMessage(["message": "please send devices"], replyHandler: { reply in
            self.handleAddDevices(reply)
        }, errorHandler: { error in
            Log.watch.notice("Tried to send from watch with error \(error, privacy: .public)")
        })
    }

    func handleAddDevices(_ devices: [String: Any]) {
        guard let deviceMap = devices as? [String: [String: String]] else {
            Log.watch
                .warning("Error parsing devices as [String: [String: String]]: \(String(describing: devices))")
            return
        }
        Task { @MainActor in await addDevices(deviceMap) }
    }

    /// Returns how many of the devices were new to the watch. The phone resends
    /// every device it knows, so unless `restoreDeleted` is set, devices the
    /// user deleted on the watch stay deleted.
    @MainActor @discardableResult
    func addDevices(_ deviceMap: [String: [String: String]], restoreDeleted: Bool = false) async -> Int {
        Log.watch.notice("Trying to add devices \(deviceMap.mapValues { $0["location"] ?? "" }, privacy: .public)")
        // Delivery returns before these writes finish, and a suspension while
        // one holds the app-group flock is a 0xdead10cc kill. One
        // expiring-activity assertion covers the whole batch, since each parks
        // a Dispatch worker.
        let dontKillAssertion = QRunInBackgroundAssertion(name: "roam-watch-device-sync")
        defer { dontKillAssertion.release() }
        let dataHandler = RoamDataHandler.shared
        var added = 0
        for (id, fields) in deviceMap {
            guard let location = fields["location"] else { continue }
            let hiddenAt = fields["hiddenAt"].flatMap { ISO8601DateFormatter().date(from: $0) }
            if var existingDevice = await dataHandler.requestDevice(id: id) {
                await applySyncedApps(fields, deviceId: id)
                let name = fields["name"] ?? existingDevice.name
                // Each write reloads every observer, and the phone repeats the
                // same map over three channels.
                guard name != existingDevice.name || location != existingDevice.location
                    || (hiddenAt == nil) != (existingDevice.hiddenAt == nil)
                else { continue }
                Log.watch.notice("Device already exists, only updating name, location \(id, privacy: .public)")
                existingDevice.name = name
                existingDevice.location = location
                existingDevice.hiddenAt = hiddenAt
                try? await dataHandler.setDeviceDetails(device: existingDevice)
                continue
            }
            if WatchDeletedDevices.contains(id) {
                guard restoreDeleted else { continue }
                WatchDeletedDevices.forget(id)
            }
            // Phones older than this build send neither field; the id is the udn.
            let newId = try? await dataHandler.addDevice(
                location: location,
                friendlyDeviceName: fields["name"] ?? getGlobalNewDeviceName(),
                udn: fields["udn"] ?? id,
                serial: fields["serial"],
                hidden: hiddenAt != nil
            )
            if let newId {
                added += 1
                await applySyncedApps(fields, deviceId: newId)
            }
        }
        return added
    }

    /// Takes the phone's app list when it differs from the watch's, which is
    /// empty whenever the watch has never reached the TV itself.
    @MainActor
    private func applySyncedApps(_ fields: [String: String], deviceId: String) async {
        let dataHandler = RoamDataHandler.shared
        let existing = await dataHandler.requestDeviceApps(deviceId: deviceId)
        guard let apps = WatchDeviceSync.decodeApps(fields, deviceId: deviceId, existing: existing),
            !apps.isEmpty,
            apps.map(\.id) != existing.map(\.id) || apps.map(\.name) != existing.map(\.name)
        else { return }
        Log.watch.notice("Taking \(apps.count, privacy: .public) apps for \(deviceId, privacy: .public) from the phone")
        do {
            try await dataHandler.setDeviceApps(deviceId: deviceId, apps: apps)
        } catch {
            Log.watch.error("Failed to save apps from the phone for \(deviceId, privacy: .public): \(error, privacy: .public)")
        }
    }

    func session(_ session: WCSession, activationDidCompleteWith _: WCSessionActivationState, error: (any Error)?) {
        if let error {
            Log.watch.notice("WCSession activated from watchOS with error \(error, privacy: .public)")
        } else {
            Log.watch.notice("WCSession activated from watchOS successfully!")
        }
        NotificationCenter.default.post(name: Self.reachabilityChanged, object: nil)
        // Send message to iphone
        session.sendMessage(["message": "please send devices"], replyHandler: { reply in
            self.handleAddDevices(reply)
        }, errorHandler: { error in
            Log.watch.notice("Tried to send from watch with error \(error, privacy: .public)")
        })
    }
}

extension WatchConnectivity {
    /// Asks the phone to run `request` over its `ecp-session` connection.
    func relay(_ request: ECPRelayRequest) async -> Result<Void, ECPRelayFailure> {
        let session = WCSession.default
        guard session.activationState == .activated, session.isReachable else {
            Log.watch.notice("Cannot relay to the phone: it is not reachable")
            return .failure(.phoneUnreachable)
        }
        let message = ECPRelayMessage.encode(request)
        return await withCheckedContinuation { continuation in
            session.sendMessage(message, replyHandler: { reply in
                continuation.resume(returning: ECPRelayMessage.decodeReply(reply))
            }, errorHandler: { error in
                Log.watch.notice("Relay to the phone failed: \(error, privacy: .public)")
                continuation.resume(returning: .failure(.phoneUnreachable))
            })
        }
    }
}

extension WatchConnectivity {
    /// Asks the phone to start headphones mode for `deviceId` and returns where to connect.
    func startAudioRelay(deviceId: String, location: String) async -> Result<WatchAudioRelayMessage.Endpoint, WatchAudioRelayError> {
        let session = WCSession.default
        guard session.activationState == .activated, session.isReachable else {
            Log.watch.notice("Cannot start the audio relay: the phone is not reachable")
            return .failure(.phoneUnreachable)
        }
        return await withCheckedContinuation { continuation in
            session.sendMessage(WatchAudioRelayMessage.start(deviceId: deviceId, location: location), replyHandler: { reply in
                continuation.resume(returning: WatchAudioRelayMessage.decodeReply(reply))
            }, errorHandler: { error in
                Log.watch.notice("Starting the audio relay failed: \(error, privacy: .public)")
                continuation.resume(returning: .failure(.phoneUnreachable))
            })
        }
    }

    /// Asks the phone whether the TV supports the relayed headphones mode. Nil when unknown.
    func checkAudioRelaySupport(deviceId: String, location: String) async -> Bool? {
        let session = WCSession.default
        guard session.activationState == .activated, session.isReachable else { return nil }
        return await withCheckedContinuation { continuation in
            session.sendMessage(WatchAudioRelayMessage.check(deviceId: deviceId, location: location), replyHandler: { reply in
                continuation.resume(returning: reply["supported"] as? Bool)
            }, errorHandler: { error in
                Log.watch.notice("Checking audio relay support failed: \(error, privacy: .public)")
                continuation.resume(returning: nil)
            })
        }
    }

    func stopAudioRelay() {
        WCSession.default.sendMessage(WatchAudioRelayMessage.stop(), replyHandler: { _ in }, errorHandler: { error in
            Log.watch.notice("Stopping the audio relay failed: \(error, privacy: .public)")
        })
    }
}

/// The phone's last answer on relay support, per TV. Rechecked after a day when
/// unsupported and a week when supported, since firmware updates change it.
enum WatchRelaySupport {
    private static let key = "watchRelaySupport"

    static func cached(_ deviceId: String) -> Bool? {
        entry(deviceId)?.supported
    }

    static func isStale(_ deviceId: String) -> Bool {
        guard let entry = entry(deviceId) else { return true }
        let lifetime: TimeInterval = entry.supported ? 7 * 86400 : 86400
        return -entry.checkedAt.timeIntervalSinceNow > lifetime
    }

    static func record(_ deviceId: String, supported: Bool) {
        var all = UserDefaults.standard.dictionary(forKey: key) ?? [:]
        all[deviceId] = ["supported": supported, "checkedAt": Date()]
        UserDefaults.standard.set(all, forKey: key)
    }

    private static func entry(_ deviceId: String) -> (supported: Bool, checkedAt: Date)? {
        guard let fields = UserDefaults.standard.dictionary(forKey: key)?[deviceId] as? [String: Any],
              let supported = fields["supported"] as? Bool,
              let checkedAt = fields["checkedAt"] as? Date
        else { return nil }
        return (supported, checkedAt)
    }
}

enum PhoneDiscoveryOutcome: Equatable, Sendable {
    /// `known` counts every TV the phone has saved, `added` those new to the watch.
    case finished(known: Int, added: Int)
    case phoneUnreachable
}

extension WatchConnectivity {
    func discoverThroughPhone() async -> PhoneDiscoveryOutcome {
        let session = WCSession.default
        guard session.activationState == .activated, session.isReachable else {
            Log.watch.notice("Cannot search through the phone: it is not reachable")
            return .phoneUnreachable
        }
        let reply: [String: [String: String]]? = await withCheckedContinuation { continuation in
            session.sendMessage(WatchDiscoveryMessage.request(), replyHandler: { reply in
                continuation.resume(returning: reply as? [String: [String: String]])
            }, errorHandler: { error in
                Log.watch.notice("Search through the phone failed: \(error, privacy: .public)")
                continuation.resume(returning: nil)
            })
        }
        guard let deviceMap = reply else {
            return .phoneUnreachable
        }
        let added = await addDevices(deviceMap, restoreDeleted: true)
        return .finished(known: deviceMap.count, added: added)
    }
}

/// Runs remote actions from the watch: direct HTTP ECP where the TV allows it,
/// otherwise through the phone.
enum WatchECPRelay {
    static let router = ECPWatchRouter(memory: ECPRestrictionMemory(defaults: .standard))

    static func perform(_ action: ECPRelayAction, on device: Device) async -> ECPRouteOutcome {
        let request = ECPRelayRequest(action: action, deviceId: device.id, location: device.location)
        let macs = device.macs()
        return await router.perform(
            deviceId: device.id,
            direct: { await directECPAction(action, location: request.location, macs: macs) },
            relay: { await WatchConnectivity.shared.relay(request) }
        )
    }

    /// Notes a 403 from a query, so the next action skips direct HTTP.
    static func noteRefused(deviceId: String) {
        router.memory.markRestricted(deviceId, at: Date())
    }
}
