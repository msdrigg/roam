import os.log
import UIKit
import WatchConnectivity

final class WatchConnectivity: NSObject, WCSessionDelegate, Sendable {
    static let shared = WatchConnectivity()
    @MainActor private var inbox = WatchDeviceSync.Inbox()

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

    /// The file is deleted once this returns, so it is read here.
    func session(_: WCSession, didReceive file: WCSessionFile) {
        guard let info = WatchIconMessage.decodeFileMetadata(file.metadata),
            let data = try? Data(contentsOf: file.fileURL)
        else { return }
        Task { @MainActor in await WatchPhoneIcons.take([info.hash: data], icons: [info.appId: info.hash], deviceId: info.deviceId) }
    }

    static let reachabilityChanged = Notification.Name("RoamPhoneReachabilityChanged")

    func sessionReachabilityDidChange(_ session: WCSession) {
        Log.watch.notice("WCSession reachablilty changed from watchOS to: \(session.isReachable, privacy: .public)")
        NotificationCenter.default.post(name: Self.reachabilityChanged, object: nil)
        guard session.activationState == .activated, session.isReachable else { return }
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
        Task { @MainActor in
            var batch = inbox.receive(deviceMap)
            while let devices = batch {
                await addDevices(devices)
                batch = inbox.advance()
            }
        }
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
                // Each write reloads every observer.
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
        await updateAppList(fields, deviceId: deviceId)
        await dataHandler.adoptAppIcons(deviceId: deviceId, icons: WatchPhoneIcons.icons(for: deviceId))
    }

    @MainActor
    private func updateAppList(_ fields: [String: String], deviceId: String) async {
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

    /// Asks the phone for the icons the watch lacks, after the watch could not
    /// fetch them from the TV itself. Each reply holds what fits in one
    /// message, so this asks again while the replies keep filling gaps.
    @MainActor
    func fetchIconsFromPhone(device: Device) async {
        await WatchPhoneIcons.repair(deviceId: device.id)
        var missing = await missingIcons(device.id)
        guard let first = missing, WatchPhoneIcons.shouldAsk(deviceId: device.id, missing: first) else { return }
        for _ in 0..<6 {
            guard let asking = missing, await askPhoneForIcons(device: device, missing: asking) else { return }
            missing = await missingIcons(device.id)
            guard let left = missing, left.count < asking.count else { return }
        }
    }

    /// Nil when nothing is missing.
    @MainActor
    private func missingIcons(_ deviceId: String) async -> [String]? {
        let apps = await RoamDataHandler.shared.requestDeviceApps(deviceId: deviceId)
        let missing = apps.filter { $0.iconHash == nil }.map(\.id)
        return apps.isEmpty || !missing.isEmpty ? missing : nil
    }

    @MainActor
    private func askPhoneForIcons(device: Device, missing: [String]) async -> Bool {
        let session = WCSession.default
        guard session.activationState == .activated, session.isReachable else { return false }
        Log.watch.notice("Asking the phone for \(missing.count, privacy: .public) app icons for \(device.id, privacy: .public)")
        let request = WatchIconMessage.request(deviceId: device.id, location: device.location, missing: missing)
        typealias Reply = (apps: String?, icons: [String: String], data: [String: Data])
        // WatchConnectivity calls these handlers off the main queue, so they
        // must not inherit this function's main-actor isolation.
        let reply: Reply? = await withCheckedContinuation { continuation in
            session.sendMessage(request, replyHandler: { @Sendable reply in
                continuation.resume(returning: (
                    reply["apps"] as? String,
                    WatchIconMessage.decodeIcons(reply["icons"] as? String),
                    reply["iconData"] as? [String: Data] ?? [:]
                ))
            }, errorHandler: { @Sendable error in
                Log.watch.notice("Asking the phone for icons failed: \(error, privacy: .public)")
                continuation.resume(returning: nil)
            })
        }
        guard let reply else { return false }
        Log.watch.notice("The phone sent \(reply.data.count, privacy: .public) icons for \(device.id, privacy: .public)")
        if let apps = reply.apps {
            await applySyncedApps(["apps": apps], deviceId: device.id)
        }
        await WatchPhoneIcons.take(reply.data, icons: reply.icons, deviceId: device.id)
        return !reply.data.isEmpty
    }

    func session(_ session: WCSession, activationDidCompleteWith _: WCSessionActivationState, error: (any Error)?) {
        if let error {
            Log.watch.notice("WCSession activated from watchOS with error \(error, privacy: .public)")
        } else {
            Log.watch.notice("WCSession activated from watchOS successfully!")
        }
        NotificationCenter.default.post(name: Self.reachabilityChanged, object: nil)
        guard session.activationState == .activated, session.isReachable else { return }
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

/// Icons the phone sent, and which app each belongs to. Remembered because a
/// file can land before the app list that names its app.
enum WatchPhoneIcons {
    private static let key = "watch-phone-icons"
    private static let askedKey = "watch-phone-icons-asked"
    /// Some apps have no icon at all (sideloaded dev channels answer 404), so
    /// the same request is not repeated sooner than this.
    private static let askInterval: TimeInterval = 3600

    static func shouldAsk(deviceId: String, missing: [String]) -> Bool {
        let signature = missing.sorted().joined(separator: ",")
        var asked = UserDefaults.standard.dictionary(forKey: askedKey) ?? [:]
        if let last = asked[deviceId] as? [String: Any], last["missing"] as? String == signature,
            let at = last["at"] as? Date, -at.timeIntervalSinceNow < askInterval
        {
            return false
        }
        asked[deviceId] = ["missing": signature, "at": Date()]
        UserDefaults.standard.set(asked, forKey: askedKey)
        return true
    }

    static func icons(for deviceId: String) -> [String: String] {
        (UserDefaults.standard.dictionary(forKey: key)?[deviceId] as? [String: String]) ?? [:]
    }

    private static func remember(_ icons: [String: String], for deviceId: String) {
        guard !icons.isEmpty else { return }
        var all = UserDefaults.standard.dictionary(forKey: key) ?? [:]
        all[deviceId] = self.icons(for: deviceId).merging(icons) { _, new in new }
        UserDefaults.standard.set(all, forKey: key)
    }

    /// Stores `data`, keyed by icon hash, and points `icons` (app id to hash) at it.
    @MainActor
    static func take(_ data: [String: Data], icons: [String: String], deviceId: String) async {
        let dontKillAssertion = QRunInBackgroundAssertion(name: "roam-watch-icons")
        defer { dontKillAssertion.release() }
        var icons = icons
        for (hash, bytes) in data {
            guard WatchIconMessage.verified(bytes, hash: hash) else {
                Log.watch.error("Dropping an icon from the phone whose hash does not match")
                continue
            }
            guard let stored = await storeDecodable(bytes, hash: hash), stored != hash else { continue }
            for (appId, appHash) in icons where appHash == hash {
                icons[appId] = stored
            }
        }
        remember(icons, for: deviceId)
        await RoamDataHandler.shared.adoptAppIcons(deviceId: deviceId, icons: self.icons(for: deviceId))
    }

    /// Stores an icon the watch can draw and returns its hash. watchOS cannot
    /// decode WebP, which iOS stores as Roku sends it, so those become PNG.
    private static func storeDecodable(_ bytes: Data, hash: String) async -> String? {
        var bytes = bytes
        var hash = hash
        if UIImage(data: bytes) == nil {
            guard let png = try? await decodeImage(data: bytes, mimeType: "image/webp") else {
                Log.watch.error("Dropping an icon from the phone the watch cannot decode")
                return nil
            }
            bytes = png
            hash = fastHashData(data: png)
        }
        if !iconFileExists(hash: hash) {
            do {
                try storeIconToDisk(iconData: bytes, hash: hash)
            } catch {
                Log.watch.error("Failed to store an icon from the phone: \(error, privacy: .public)")
                return nil
            }
        }
        return hash
    }

    private static let checkedKey = "watch-phone-icons-checked"

    /// Converts icons an earlier build stored in a format the watch cannot draw.
    @MainActor
    static func repair(deviceId: String) async {
        var checked = Set(UserDefaults.standard.stringArray(forKey: checkedKey) ?? [])
        let apps = await RoamDataHandler.shared.requestDeviceApps(deviceId: deviceId)
        var converted: [String: String] = [:]
        var fixed: [String: String] = [:]
        for app in apps {
            guard let hash = app.iconHash, !checked.contains(hash) || converted[hash] != nil else { continue }
            if let replacement = converted[hash] {
                fixed[app.id] = replacement
                continue
            }
            checked.insert(hash)
            guard let url = iconFileURL(hash: hash), let bytes = try? Data(contentsOf: url),
                UIImage(data: bytes) == nil,
                let replacement = await storeDecodable(bytes, hash: hash), replacement != hash
            else { continue }
            converted[hash] = replacement
            checked.insert(replacement)
            fixed[app.id] = replacement
        }
        UserDefaults.standard.set(Array(checked), forKey: checkedKey)
        guard !fixed.isEmpty else { return }
        Log.watch.notice("Converted \(converted.count, privacy: .public) undecodable icons for \(deviceId, privacy: .public)")
        remember(fixed, for: deviceId)
        await RoamDataHandler.shared.adoptAppIcons(deviceId: deviceId, icons: fixed)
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

    /// Notes a query the TV never answered. Only a later 403 shows the
    /// limited-control card again.
    static func noteOffline(deviceId: String) {
        router.memory.markOffline(deviceId, at: Date())
    }

    /// A query the limited mode refuses went through, so the TV allows HTTP.
    static func noteAccepted(deviceId: String) {
        router.memory.clear(deviceId)
    }
}
