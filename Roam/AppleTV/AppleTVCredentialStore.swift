import Foundation
import OSLog
import RoamAppleTV
import Security

/// Pairing keys per Apple TV, in the app group's keychain access group so the
/// CLI and App Intents running in other processes can read them.
enum AppleTVCredentialStore {
    private static let service = "io.msd3.roam.appletv-credentials"

    private static func baseQuery(deviceID: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: deviceID,
            kSecUseDataProtectionKeychain as String: true,
        ]
    }

    static func load(deviceID: String) -> AppleTVCredentials? {
        var query = baseQuery(deviceID: deviceID)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else {
            if status != errSecItemNotFound {
                Log.data.error("Could not read Apple TV credentials: \(status, privacy: .public)")
            }
            return nil
        }
        do {
            return try JSONDecoder().decode(AppleTVCredentials.self, from: data)
        } catch {
            Log.data.error("Discarding unreadable Apple TV credentials: \(error, privacy: .public)")
            delete(deviceID: deviceID)
            return nil
        }
    }

    @discardableResult
    static func save(_ credentials: AppleTVCredentials, deviceID: String) -> Bool {
        guard let data = try? JSONEncoder().encode(credentials) else { return false }
        delete(deviceID: deviceID)
        var attributes = baseQuery(deviceID: deviceID)
        attributes[kSecValueData as String] = data
        // Readable after first unlock so an intent can connect from the lock screen.
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly

        var shared = attributes
        shared[kSecAttrAccessGroup as String] = roamAppGroup
        var status = SecItemAdd(shared as CFDictionary, nil)
        if status == errSecMissingEntitlement {
            status = SecItemAdd(attributes as CFDictionary, nil)
        }
        if status != errSecSuccess {
            Log.data.error("Could not store Apple TV credentials: \(status, privacy: .public)")
        }
        return status == errSecSuccess
    }

    static func delete(deviceID: String) {
        SecItemDelete(baseQuery(deviceID: deviceID) as CFDictionary)
    }
}
