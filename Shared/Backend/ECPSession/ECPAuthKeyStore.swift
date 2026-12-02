#if !os(watchOS) || !WIDGET
import DeviceCheck
import Foundation
import OSLog
import Security

struct StoredECPAuthKeyMap: Codable, Sendable, Equatable {
    let map: ECPAuthKeyMap
    let fetchedAt: Date
}

/// Keychain storage for the key map, shared with the widget extensions
/// through the app group when the entitlement allows it.
struct ECPAuthKeychain: Sendable {
    var service = "io.msd3.roam.ecp-auth-keys"
    var account = "key-map"

    private var baseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecUseDataProtectionKeychain as String: true,
        ]
    }

    func load() -> StoredECPAuthKeyMap? {
        var query = baseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else {
            if status != errSecItemNotFound {
                Log.backend.error("Could not read the ECP key map from the Keychain: \(status, privacy: .public)")
            }
            return nil
        }
        do {
            return try JSONDecoder().decode(StoredECPAuthKeyMap.self, from: data)
        } catch {
            Log.backend.error("Discarding an unreadable ECP key map: \(error, privacy: .public)")
            delete()
            return nil
        }
    }

    @discardableResult
    func save(_ stored: StoredECPAuthKeyMap) -> OSStatus {
        guard let data = try? JSONEncoder().encode(stored) else {
            return errSecParam
        }
        delete()
        var attributes = baseQuery
        attributes[kSecValueData as String] = data
        // Readable after first unlock so a widget can connect from the lock
        // screen, and never synchronised to other devices.
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly

        var shared = attributes
        shared[kSecAttrAccessGroup as String] = roamAppGroup
        var status = SecItemAdd(shared as CFDictionary, nil)
        if status == errSecMissingEntitlement {
            status = SecItemAdd(attributes as CFDictionary, nil)
        }
        if status != errSecSuccess {
            Log.backend.error("Could not store the ECP key map in the Keychain: \(status, privacy: .public)")
        }
        return status
    }

    func delete() {
        SecItemDelete(baseQuery as CFDictionary)
    }
}

/// Holds the ECP key map in memory, backed by the Keychain, and refreshes it
/// from the backend.
///
/// Only the main app and the watch app fetch. The widget extensions cannot
/// attest and read what the app stored.
final class ECPAuthKeyStore: Sendable {
    static let shared = ECPAuthKeyStore()

    static let maxAge: TimeInterval = 24 * 60 * 60
    /// Spacing between fetch attempts in one process, so a TV that refuses
    /// every key or an offline backend does not turn reconnects into requests.
    static let minAttemptInterval: TimeInterval = 15 * 60

    private struct State {
        var loaded = false
        var stored: StoredECPAuthKeyMap?
        var lastAttempt: Date?
        var inFlight = false
    }

    private let keychain: ECPAuthKeychain
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(keychain: ECPAuthKeychain = ECPAuthKeychain()) {
        self.keychain = keychain
    }

    var stored: StoredECPAuthKeyMap? {
        let keychain = self.keychain
        return state.withLock { state in
            if !state.loaded {
                state.stored = keychain.load()
                state.loaded = true
            }
            return state.stored
        }
    }

    func candidates(firmware: String?) -> [ECPAuthKey] {
        stored?.map.candidates(firmware: firmware) ?? [.builtIn]
    }

    /// Fetches the map if it is missing or a day old.
    func refreshIfStale() {
        if let fetchedAt = stored?.fetchedAt, abs(fetchedAt.timeIntervalSinceNow) < Self.maxAge {
            return
        }
        refresh(reason: "stale")
    }

    /// Fetches the map after a TV refused the key it selected.
    func refreshAfterRejection() {
        refresh(reason: "rejected")
    }

    private func refresh(reason: String) {
        guard Self.canFetch else {
            return
        }
        let shouldStart = state.withLock { state in
            if state.inFlight {
                return false
            }
            if let lastAttempt = state.lastAttempt, abs(lastAttempt.timeIntervalSinceNow) < Self.minAttemptInterval {
                return false
            }
            state.inFlight = true
            state.lastAttempt = .now
            return true
        }
        guard shouldStart else {
            return
        }
        Task.detached(priority: .utility) {
            defer { self.state.withLock { $0.inFlight = false } }
            do {
                let map = try await Self.fetch()
                self.update(StoredECPAuthKeyMap(map: map, fetchedAt: .now))
                Log.backend.notice(
                    "Fetched ECP key map v\(map.version, privacy: .public) with \(map.keys.count, privacy: .public) ranges (\(reason, privacy: .public))"
                )
            } catch {
                Log.backend.notice("Could not fetch the ECP key map (\(reason, privacy: .public)): \(error, privacy: .public)")
            }
        }
    }

    func update(_ stored: StoredECPAuthKeyMap) {
        keychain.save(stored)
        state.withLock { state in
            state.stored = stored
            state.loaded = true
        }
    }

    /// App Attest is the only credential the route accepts, so a process that
    /// cannot attest does not ask.
    private static var canFetch: Bool {
        let attestingApps = ["com.msdrigg.roam", "com.msdrigg.roam.watchkitapp"]
        return attestingApps.contains(Bundle.main.bundleIdentifier ?? "") && DCAppAttestService.shared.isSupported
    }

    private static func fetch() async throws -> ECPAuthKeyMap {
        guard let url = URL(string: "\(globalBackendURL)/v3/ecp/auth-keys") else {
            throw URLError(.badURL)
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = BackendTimeout.poll
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData

        let (data, response) = try await BackendAuth.shared.attestedData(
            for: request, using: PinnedBackendSession.shared)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            let status = (response as? HTTPURLResponse)?.statusCode ?? -1
            Log.backend.error("ECP key map request failed with status \(status, privacy: .public)")
            throw URLError(.badServerResponse)
        }
        return try JSONDecoder().decode(ECPAuthKeyMap.self, from: data)
    }
}

/// Tells the backend that a TV refused sign-in without offering `client-id`,
/// once per TV and app build. The body carries the same installation info
/// other reports do, plus the TV's firmware, model and offered methods.
final class ECPAuthMethodReporter: Sendable {
    static let shared = ECPAuthMethodReporter()

    private struct Report: Encodable {
        let firmware: String?
        let model: String?
        let offeredMethods: [String]
        let installationInfo: InstallationInfo
    }

    func reportOnce(location: String, firmware: String?, model: String?, offeredMethods: [String]) {
        guard Bundle.main.bundleIdentifier == "com.msdrigg.roam" else {
            return
        }
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "--"
        let marker = "ecp-auth-method-report:\(location)|\(build)"
        guard !UserDefaults.standard.bool(forKey: marker) else {
            return
        }
        UserDefaults.standard.set(true, forKey: marker)

        let report = Report(
            firmware: firmware, model: model, offeredMethods: offeredMethods, installationInfo: InstallationInfo())
        Task.detached(priority: .utility) {
            do {
                try await Self.send(report)
                Log.backend.notice("Reported a TV that no longer offers client-id sign-in")
            } catch {
                // Cleared so a later failure gets another chance to report.
                UserDefaults.standard.removeObject(forKey: marker)
                Log.backend.notice("Could not report the ECP auth method failure: \(error, privacy: .public)")
            }
        }
    }

    private static func send(_ report: Report) async throws {
        guard let url = URL(string: "\(globalBackendURL)/v3/ecp/auth-report") else {
            throw URLError(.badURL)
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = BackendTimeout.poll
        request.httpBody = try JSONEncoder().encode(report)
        let (_, response) = try await BackendAuth.shared.authorizedData(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }
    }
}
#endif
