import AppIntents
import Foundation

extension Array {
    /// Exact matches win over partial ones, so a Shortcut passing "TV" isn't asked to choose between "TV" and "TV 2".
    func matchingName(_ query: String, name: (Element) -> String) -> [Element] {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return [] }
        let exact = filter {
            name($0).compare(query, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
        }
        return exact.isEmpty ? filter { name($0).localizedStandardContains(query) } : exact
    }
}

public enum DeviceKind: String, Codable, Sendable, CaseIterable {
    case roku
    case appleTV = "apple-tv"
}

@available(iOS 16.0, macOS 13.0, watchOS 9.0, *)
public struct Device: AppEntity, Equatable, Identifiable, Hashable, Codable {
    public var name: String
    public var location: String
    public var udn: String
    /// Optional so device JSON written before Apple TV support still decodes.
    private var storedKind: DeviceKind?
    public var serial: String?
    public var lastSentToWatch: Date?

    public var lastSelectedAt: Date?
    public var lastSyncAt: Date?
    public var lastOnlineAt: Date?
    public var lastScannedAt: Date?
    public var hiddenAt: Date?

    // DisplayOff or PowerOn or Suspend
    public var powerMode: String?
    public var networkType: String?
    public var wifiMAC: String?
    public var ethernetMAC: String?

    public var rtcpPort: UInt16?
    public var supportsDatagram: Bool?
    public var iconHash: String?

    public var vendorName: String?
    public var modelName: String?
    public var modelNumber: String?
    public var modelRegion: String?
    public var friendlyModelName: String?
    public var isTV: Bool?
    public var isStick: Bool?
    public var isPoweredByTV: Bool?
    public var uiResolution: String?
    public var softwareVersion: String?
    public var buildNumber: String?
    public var supportsAudioSettings: Bool?
    public var supportsPrivateListening: Bool?
    public var supportsFindRemote: Bool?
    public var supportsSuspend: Bool?
    public var supportsAirplay: Bool?
    public var supportsEthernet: Bool?
    public var supportsWakeOnWlan: Bool?
    public var headphonesConnected: Bool?
    public var country: String?
    public var timeZone: String?
    /// Wi-Fi names the TV has reported, newest first.
    public var seenNetworks: [String]?

    public var id: String {
        udn
    }

    public var kind: DeviceKind {
        get { storedKind ?? .roku }
        set { storedKind = newValue }
    }

    var isAppleTV: Bool {
        kind == .appleTV
    }

    var canFindRemote: Bool {
        !isAppleTV && supportsFindRemote == true
    }

    mutating func updateFindRemote(from info: DeviceInfo) -> Bool {
        guard !isAppleTV, info.udn == udn, supportsFindRemote != info.canFindRemote else { return false }
        supportsFindRemote = info.canFindRemote
        return true
    }

    var fallbackSystemImage: String {
        isAppleTV ? "appletv" : "tv"
    }

    /// Roku UDNs start with `uuid:`, so this prefix keeps the two id spaces apart.
    static let appleTVUDNPrefix = "apple-tv:"
    static let companionScheme = "companion"

    static func appleTVUDN(serviceID: String) -> String {
        appleTVUDNPrefix + serviceID
    }

    var appleTVServiceID: String? {
        guard isAppleTV, udn.hasPrefix(Self.appleTVUDNPrefix) else { return nil }
        return String(udn.dropFirst(Self.appleTVUDNPrefix.count))
    }

    /// `companion://host:port`, with an IPv6 host in brackets.
    static func companionLocation(host: String, port: UInt16) -> String {
        let formattedHost = host.contains(":") ? "[\(host)]" : host
        return "\(companionScheme)://\(formattedHost):\(port)"
    }

    /// Parsed by hand because a scoped IPv6 host such as `fe80::1%en0` is not a valid URL.
    var companionEndpoint: (host: String, port: UInt16)? {
        let prefix = "\(Self.companionScheme)://"
        guard location.hasPrefix(prefix) else { return nil }
        let rest = location.dropFirst(prefix.count)
        guard let colon = rest.lastIndex(of: ":"), let port = UInt16(rest[rest.index(after: colon)...]) else {
            return nil
        }
        var host = String(rest[..<colon])
        if host.hasPrefix("["), host.hasSuffix("]") {
            host = String(host.dropFirst().dropLast())
        }
        guard !host.isEmpty else { return nil }
        return (host, port)
    }

    init(
        name: String, location: String, udn: String,
        kind: DeviceKind = .roku,
        serial: String? = nil, lastSentToWatch: Date? = nil,
        lastSelectedAt: Date? = nil, lastOnlineAt: Date? = nil,
        lastScannedAt: Date? = nil, hiddenAt: Date? = nil,
        powerMode: String? = nil, networkType: String? = nil,
        wifiMAC: String? = nil, ethernetMAC: String? = nil,
        rtcpPort: UInt16? = nil, supportsDatagram: Bool? = nil,
        iconHash: String? = nil,
        vendorName: String? = nil, modelName: String? = nil,
        modelNumber: String? = nil, modelRegion: String? = nil,
        friendlyModelName: String? = nil,
        isTV: Bool? = nil, isStick: Bool? = nil, isPoweredByTV: Bool? = nil,
        uiResolution: String? = nil, softwareVersion: String? = nil,
        buildNumber: String? = nil,
        supportsAudioSettings: Bool? = nil,
        supportsPrivateListening: Bool? = nil,
        supportsFindRemote: Bool? = nil, supportsSuspend: Bool? = nil,
        supportsAirplay: Bool? = nil, supportsEthernet: Bool? = nil,
        supportsWakeOnWlan: Bool? = nil,
        headphonesConnected: Bool? = nil,
        country: String? = nil, timeZone: String? = nil
    ) {
        self.serial = serial
        self.name = name
        self.location = location
        self.udn = udn
        self.storedKind = kind
        self.lastSentToWatch = lastSentToWatch
        self.lastSelectedAt = lastSelectedAt
        self.lastOnlineAt = lastOnlineAt
        self.lastScannedAt = lastScannedAt
        self.hiddenAt = hiddenAt
        self.powerMode = powerMode
        self.networkType = networkType
        self.wifiMAC = wifiMAC
        self.ethernetMAC = ethernetMAC
        self.rtcpPort = rtcpPort
        self.supportsDatagram = supportsDatagram
        self.iconHash = iconHash
        self.vendorName = vendorName
        self.modelName = modelName
        self.modelNumber = modelNumber
        self.modelRegion = modelRegion
        self.friendlyModelName = friendlyModelName
        self.isTV = isTV
        self.isStick = isStick
        self.isPoweredByTV = isPoweredByTV
        self.uiResolution = uiResolution
        self.softwareVersion = softwareVersion
        self.buildNumber = buildNumber
        self.supportsAudioSettings = supportsAudioSettings
        self.supportsPrivateListening = supportsPrivateListening
        self.supportsFindRemote = supportsFindRemote
        self.supportsSuspend = supportsSuspend
        self.supportsAirplay = supportsAirplay
        self.supportsEthernet = supportsEthernet
        self.supportsWakeOnWlan = supportsWakeOnWlan
        self.headphonesConnected = headphonesConnected
        self.country = country
        self.timeZone = timeZone
    }

    public var iconURL: URL? {
        guard let iconHash else { return nil }

        // Read from view bodies, so this must stay allocation-cheap and must not
        // touch `containermanagerd` -- see `roamAppGroupContainerURL()`.
        guard let containerURL = roamAppGroupContainerURL() else {
            Log.data.error("Unable to get group container URL")
            return nil
        }

        return containerURL
            .appendingPathComponent("roku-icons", isDirectory: true)
            .appendingPathComponent(iconHash)
    }

    func powerModeOn() -> Bool {
        powerMode == "PowerOn"
    }

    var visible: Bool {
        return self.hiddenAt == nil
    }

    static let maxSeenNetworks = 8

    /// Moves `name` to the front of `seenNetworks`. Returns whether anything changed.
    @discardableResult
    mutating func recordSeenNetwork(_ name: String?) -> Bool {
        guard let name = name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { return false }
        var networks = seenNetworks ?? []
        guard networks.first != name else { return false }
        networks.removeAll { $0 == name }
        networks.insert(name, at: 0)
        seenNetworks = Array(networks.prefix(Self.maxSeenNetworks))
        return true
    }

    var ipv4Address: IP4Address? {
        URL(string: location)?.host().flatMap { IP4Address(string: $0) }
    }

    public static let typeDisplayRepresentation = TypeDisplayRepresentation(name: LocalizedStringResource("Device", comment: "TV Device Selection Option"))

    /// Widgets and the watch reach a TV over ECP only, so they never offer an Apple TV.
    static var controllableInThisProcess: (Device) -> Bool {
        #if WIDGET || os(watchOS)
            { !$0.isAppleTV }
        #else
            { _ in true }
        #endif
    }

    public struct DeviceQuery: EntityStringQuery {
        public init() {}

        public func entities(for identifiers: [Device.ID]) async throws -> [Device] {
            let dataHandler = try await RoamDataHandler.sharedChecked()
            let deviceIds = await dataHandler.requestDeviceList().filter { id in
                identifiers.contains(id)
            }
            return await dataHandler.requestAllDevices(deviceIds).filter(Device.controllableInThisProcess)
        }

        public func entities(matching string: String) async throws -> [Device] {
            let dataHandler = try await RoamDataHandler.sharedChecked()
            let deviceIds = await dataHandler.requestDeviceList()
            let devices = await dataHandler.requestAllDevices(deviceIds)
            let matches = devices.filter(Device.controllableInThisProcess).matchingName(string, name: \.name)
            // With an empty result Shortcuts runs the action without a device, which controls the selected TV instead.
            guard !matches.isEmpty else { throw IntentError.noDeviceNamed(string) }
            return matches
        }

        public func suggestedEntities() async throws -> [Device] {
            let dataHandler = try await RoamDataHandler.sharedChecked()
            let deviceIds = await dataHandler.requestDeviceList()
            let devices = await dataHandler.requestAllDevices(deviceIds).filter(Device.controllableInThisProcess)
            return devices.sorted { a, b in
                a.lastSelectedAt ?? Date.distantPast < b.lastSelectedAt ?? Date.distantPast
            }
        }
    }

    public static let defaultQuery = DeviceQuery()

    public var displayRepresentation: DisplayRepresentation {
        if let iconURL {
            DisplayRepresentation(title: "\(name)", image: DisplayRepresentation.Image(url: iconURL))
        } else if isAppleTV {
            DisplayRepresentation(title: "\(name)", image: DisplayRepresentation.Image(systemName: "appletv"))
        } else {
            DisplayRepresentation(title: "\(name)", image: DisplayRepresentation.Image(systemName: "app.dashed"))
        }
    }

    func macs() -> [String] {
        return [self.ethernetMAC, self.wifiMAC].compactMap({$0})
    }

    func isOnline() -> Bool {
        guard let lastOnlineAt else {
            return false
        }
        return Date().timeIntervalSince(lastOnlineAt) < 60
    }

    // Explicit Equatable - broken into independent guard statements rather
    // than a flat `&&` chain. The synthesized version was 130-176ms; a flat
    // chain of 38 comparisons was 505ms; per-statement guards type-check
    // each comparison independently.
    public static func == (lhs: Device, rhs: Device) -> Bool {
        guard lhs.name == rhs.name else { return false }
        guard lhs.location == rhs.location else { return false }
        guard lhs.udn == rhs.udn else { return false }
        guard lhs.storedKind == rhs.storedKind else { return false }
        guard lhs.serial == rhs.serial else { return false }
        guard lhs.lastSentToWatch == rhs.lastSentToWatch else { return false }
        guard lhs.lastSelectedAt == rhs.lastSelectedAt else { return false }
        guard lhs.lastSyncAt == rhs.lastSyncAt else { return false }
        guard lhs.lastOnlineAt == rhs.lastOnlineAt else { return false }
        guard lhs.lastScannedAt == rhs.lastScannedAt else { return false }
        guard lhs.hiddenAt == rhs.hiddenAt else { return false }
        guard lhs.powerMode == rhs.powerMode else { return false }
        guard lhs.networkType == rhs.networkType else { return false }
        guard lhs.wifiMAC == rhs.wifiMAC else { return false }
        guard lhs.ethernetMAC == rhs.ethernetMAC else { return false }
        guard lhs.rtcpPort == rhs.rtcpPort else { return false }
        guard lhs.supportsDatagram == rhs.supportsDatagram else { return false }
        guard lhs.iconHash == rhs.iconHash else { return false }
        guard lhs.vendorName == rhs.vendorName else { return false }
        guard lhs.modelName == rhs.modelName else { return false }
        guard lhs.modelNumber == rhs.modelNumber else { return false }
        guard lhs.modelRegion == rhs.modelRegion else { return false }
        guard lhs.friendlyModelName == rhs.friendlyModelName else { return false }
        guard lhs.isTV == rhs.isTV else { return false }
        guard lhs.isStick == rhs.isStick else { return false }
        guard lhs.isPoweredByTV == rhs.isPoweredByTV else { return false }
        guard lhs.uiResolution == rhs.uiResolution else { return false }
        guard lhs.softwareVersion == rhs.softwareVersion else { return false }
        guard lhs.buildNumber == rhs.buildNumber else { return false }
        guard lhs.supportsAudioSettings == rhs.supportsAudioSettings else { return false }
        guard lhs.supportsPrivateListening == rhs.supportsPrivateListening else { return false }
        guard lhs.supportsFindRemote == rhs.supportsFindRemote else { return false }
        guard lhs.supportsSuspend == rhs.supportsSuspend else { return false }
        guard lhs.supportsAirplay == rhs.supportsAirplay else { return false }
        guard lhs.supportsEthernet == rhs.supportsEthernet else { return false }
        guard lhs.supportsWakeOnWlan == rhs.supportsWakeOnWlan else { return false }
        guard lhs.headphonesConnected == rhs.headphonesConnected else { return false }
        guard lhs.country == rhs.country else { return false }
        guard lhs.timeZone == rhs.timeZone else { return false }
        return true
    }
}

/// How the device list is ordered everywhere it is shown - the iPhone grid, the
/// iPad / macOS sidebar, the macOS device menu, and Settings.
///
/// The stored device list is always the user's own order: it is what `.manual`
/// returns, and it is the tiebreaker for the computed orders, so toggling back
/// to `.manual` never loses an arrangement the user dragged into place.
public enum DeviceSortOrder: String, CaseIterable, Identifiable, Sendable {
    case manual
    case name
    case recentlyUsed

    public var id: String { rawValue }

    /// The order the user has chosen, defaulting to their own arrangement.
    public static var current: DeviceSortOrder {
        UserDefaults.standard.string(forKey: UserDefaultKeys.deviceSortOrder)
            .flatMap(DeviceSortOrder.init(rawValue:)) ?? .manual
    }

    public static func store(_ order: DeviceSortOrder) {
        UserDefaults.standard.set(order.rawValue, forKey: UserDefaultKeys.deviceSortOrder)
    }

    public var label: String {
        switch self {
        case .manual:
            return String(
                localized: "Custom",
                comment: "Device sort option: the order the user arranged devices in"
            )
        case .name:
            return String(
                localized: "Name",
                comment: "Device sort option: alphabetical by device name"
            )
        case .recentlyUsed:
            return String(
                localized: "Recently used",
                comment: "Device sort option: most recently opened device first"
            )
        }
    }

    /// Orders `ids` for display. `ids` must be the stored (user-arranged) list.
    ///
    /// `sorted(by:)` isn't stable, so every comparison falls through to the
    /// stored position rather than leaving equal elements to swap around
    /// between calls - two devices with the same name would otherwise trade
    /// places on every refresh.
    public func apply(to ids: [String], device: (String) -> Device?) -> [String] {
        guard self != .manual else { return ids }

        let storedPosition = Dictionary(
            ids.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })

        return ids.sorted { lhs, rhs in
            switch self {
            case .manual:
                break
            case .name:
                let leftName = device(lhs)?.name ?? ""
                let rightName = device(rhs)?.name ?? ""
                let comparison = leftName.localizedStandardCompare(rightName)
                if comparison != .orderedSame {
                    return comparison == .orderedAscending
                }
            case .recentlyUsed:
                let leftSelected = device(lhs)?.lastSelectedAt
                let rightSelected = device(rhs)?.lastSelectedAt
                if leftSelected != rightSelected {
                    // A device that has never been opened sorts last.
                    guard let leftSelected else { return false }
                    guard let rightSelected else { return true }
                    return leftSelected > rightSelected
                }
            }

            return (storedPosition[lhs] ?? 0) < (storedPosition[rhs] ?? 0)
        }
    }
}

#if !os(watchOS)
import CoreSpotlight

extension Device: IndexedEntity {}
#endif
