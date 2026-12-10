import Foundation
import OSLog
import RoamAppleTV

@MainActor
enum AppleTVDevices {
    static func service(for device: Device) -> AppleTVService? {
        guard let id = device.appleTVServiceID, let endpoint = device.companionEndpoint else { return nil }
        return AppleTVService(id: id, name: device.name, host: endpoint.host, port: endpoint.port, model: device.modelName)
    }

    /// Saves a newly paired Apple TV and its keys, and selects it. Pairing the
    /// same TV again keeps its name and place in the list.
    @discardableResult
    static func savePaired(_ service: AppleTVService, credentials: AppleTVCredentials) async throws -> String {
        let id = Device.appleTVUDN(serviceID: service.id)
        guard AppleTVCredentialStore.save(credentials, deviceID: id) else {
            throw AppleTVPairingFailure.keychain
        }
        let dataHandler = RoamDataHandler.shared
        let location = Device.companionLocation(host: service.host, port: service.port)
        var device = await dataHandler.requestDevice(id: id)
            ?? Device(name: service.name, location: location, udn: id, kind: .appleTV)
        device.kind = .appleTV
        device.location = location
        device.hiddenAt = nil
        device.vendorName = "Apple"
        device.modelName = service.model
        device.friendlyModelName = service.model.map(friendlyModelName)
        device.lastOnlineAt = .now
        do {
            try await dataHandler.setDeviceDetails(device: device)
            try await dataHandler.makePrimaryDevice(id: id)
        } catch {
            AppleTVCredentialStore.delete(deviceID: id)
            throw error
        }
        Log.data.notice("Saved paired Apple TV \(id, privacy: .public)")
        return id
    }

    /// Marketing names for the model identifiers Apple TVs advertise.
    static func friendlyModelName(_ identifier: String) -> String {
        switch identifier {
        case "AppleTV5,3": "Apple TV HD"
        case "AppleTV6,2": "Apple TV 4K"
        case "AppleTV11,1": "Apple TV 4K (2nd generation)"
        case "AppleTV14,1": "Apple TV 4K (3rd generation)"
        default: identifier.hasPrefix("AppleTV") ? "Apple TV" : identifier
        }
    }
}

enum AppleTVPairingFailure: LocalizedError {
    case keychain

    var errorDescription: String? {
        String(
            localized: "Roam couldn't save the pairing keys for this Apple TV. Try again.",
            comment: "Error when the Apple TV pairing keys cannot be written to the Keychain"
        )
    }
}
