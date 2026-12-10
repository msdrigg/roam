import Network
import OSLog
import SwiftUI

@MainActor @Observable
final class NetworkMonitor {
    var networkConnection: NetworkType = .local
    private let monitor: NWPathMonitor
    private let queue = DispatchQueue.makeNetworkQueue()
#if !os(watchOS)
    weak var appDelegate: RoamAppDelegate?
#endif

    init() {
        monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            Log.network.notice("Getting new network path \(String(describing: path))")
            DispatchQueue.main.async { [weak self] in
                let previouslySatisfied = self?.networkConnection == .local
                if path.status == .satisfied {
                    if path.usesInterfaceType(.wifi) {
                        if path.isExpensive {
                            self?.networkConnection = .expensiveLocal
                        } else {
                            self?.networkConnection = .local
                        }
                    } else if path.usesInterfaceType(.wifi), !path.isExpensive {
                        self?.networkConnection = .expensiveLocal
                    } else if path.usesInterfaceType(.wiredEthernet) {
                        self?.networkConnection = .local
                    } else if path.usesInterfaceType(.cellular) {
                        self?.networkConnection = .remote
                    } else {
                        self?.networkConnection = .other
                    }
                } else {
                    self?.networkConnection = .none
                }
                Log.network
                    .notice(
                        "Getting new network \(String(describing: path), privacy: .public). Updating self type to \(String(describing: self?.networkConnection), privacy: .public)"
                    )

#if !os(watchOS)
                let nowSatisfied = self?.networkConnection == .local
                if !previouslySatisfied && nowSatisfied {
                    Task {
                        try? await self?.appDelegate?.ecpMonitor.ecpClient?.getDeviceInfo()
                    }
                }
                if path.status == .satisfied {
                    self?.appDelegate?.ecpMonitor.networkPathChanged()
                }
#endif
                DeviceLivenessMonitor.shared.refreshLocalNetwork()
            }
        }
    }

    func startMonitoring() {
        #if os(watchOS)
            // watchOS denies path evaluation to apps ("Path was denied by NECP
            // policy") while URLSession still works, so the path always reads
            // unsatisfied and every screen claimed there was no network.
            Log.network.notice("Not monitoring network paths on watchOS")
        #else
            Log.network.notice("Starting to monitor network path updates for display")
            monitor.start(queue: queue)
        #endif
    }

    enum NetworkType {
        case local
        case expensiveLocal
        case remote
        case other
        case none
    }
}

/// Live reachability for every device in a list, not just the connected one.
///
/// `Device.lastOnlineAt` is only stamped by `refreshDevice`, which runs against
/// the connected device, so every other status dot stayed grey. This asks each
/// device directly with one `query/device-info` GET while a list is on screen.
///
/// Results stay in memory: writing a timestamp per device per cycle would put
/// app-group writes in the path of a suspension (0xdead10cc). The record's own
/// `lastOnlineAt` remains the fallback until the first probe lands.
@MainActor @Observable
final class DeviceLivenessMonitor {
    static let shared = DeviceLivenessMonitor()

    /// How long a probe result is trusted before falling back to the record.
    private static let resultTTL: TimeInterval = 90
    /// Floor between two probes of the same device, so several views watching
    /// the same devices don't multiply the traffic.
    private static let minProbeInterval: TimeInterval = 8
    private static let probeTimeout: TimeInterval = 2
    private static let maxConcurrentProbes = 6
    private static let probeInterval: TimeInterval = 15

    private struct ProbeResult {
        let isOnline: Bool
        let networkName: String?
        let checkedAt: Date
    }

    private var results: [String: ProbeResult] = [:]
    private var inFlight: Set<String> = []
    private(set) var localNetwork = LocalNetworkSnapshot()

    private init() {}

    /// Whether the device is reachable right now, falling back to its own
    /// `lastOnlineAt` until this device has been probed.
    func isOnline(_ device: Device?) -> Bool {
        if inScreenshotTestingContext() { return true }
        guard let device else { return false }

        if let result = results[device.id],
            Date().timeIntervalSince(result.checkedAt) < Self.resultTTL
        {
            return result.isOnline
        }
        return device.isOnline()
    }

    func refreshLocalNetwork() {
        #if !os(watchOS)
            let snapshot = LocalNetworkSnapshot.read()
            if snapshot != localNetwork {
                if snapshot.vpnInterfaces != localNetwork.vpnInterfaces {
                    Log.network.notice(
                        "VPN interfaces now \(snapshot.vpnInterfaces, privacy: .public)")
                }
                localNetwork = snapshot
            }
        #endif
    }

    /// Wi-Fi names reported by TVs that answered within the result TTL.
    private var currentNetworkNames: Set<String> {
        let now = Date()
        return Set(results.values.compactMap { result in
            result.isOnline && now.timeIntervalSince(result.checkedAt) < Self.resultTTL ? result.networkName : nil
        })
    }

    func presence(_ device: Device?) -> DevicePresence {
        let isOnline = isOnline(device)
        #if os(watchOS)
            return isOnline ? .online : .offline
        #else
            guard let device else { return .offline }
            return DevicePresence.classify(
                isOnline: isOnline,
                deviceAddress: device.ipv4Address,
                seenNetworks: device.seenNetworks ?? [],
                local: localNetwork,
                currentNetworkNames: currentNetworkNames
            )
        #endif
    }

    /// Probes `deviceIds` on a loop until the surrounding task is cancelled.
    func probeContinually(deviceIds: [String]) async {
        while !Task.isCancelled {
            await probe(deviceIds: deviceIds)
            do {
                try await Task.sleep(for: .seconds(Self.probeInterval))
            } catch {
                return
            }
        }
    }

    func probe(deviceIds: [String]) async {
        guard !inScreenshotTestingContext(), !deviceIds.isEmpty else { return }
        refreshLocalNetwork()

        let now = Date()
        let due = deviceIds.filter { id in
            guard !inFlight.contains(id) else { return false }
            guard let result = results[id] else { return true }
            return now.timeIntervalSince(result.checkedAt) >= Self.minProbeInterval
        }
        guard !due.isEmpty else { return }

        // Claimed before the first `await`, so two views watching the same
        // devices can't both get past the filter and probe them twice.
        inFlight.formUnion(due)
        defer { inFlight.subtract(due) }

        let devices = await RoamDataHandler.shared.requestAllDevices(due)
        let knownNetworks = Dictionary(devices.map { ($0.id, $0.seenNetworks?.first) }, uniquingKeysWith: { first, _ in first })
        let targets = devices.map { (id: $0.id, location: $0.location, companion: $0.companionEndpoint) }
        guard !targets.isEmpty else { return }

        let timeout = Self.probeTimeout
        let stream = processConcurrently(
            items: targets, maxConcurrent: Self.maxConcurrentProbes
        ) { target in
            if let companion = target.companion {
                return (target.id, await probeCompanion(host: companion.host, port: companion.port, timeout: timeout))
            }
            return (target.id, await probeDeviceECP(location: target.location, timeout: timeout))
        }

        for await (id, outcome) in stream {
            results[id] = ProbeResult(isOnline: outcome.isOnline, networkName: outcome.networkName, checkedAt: Date())
            if let name = outcome.networkName, knownNetworks[id] != name {
                Task { try? await RoamDataHandler.shared.recordSeenNetwork(id: id, name: name) }
            }
        }
    }
}

/// An Apple TV has no HTTP endpoint to ask, so reachability is a TCP connect.
func probeCompanion(host: String, port: UInt16, timeout: TimeInterval) async -> (isOnline: Bool, networkName: String?) {
    #if os(watchOS)
        return (false, nil)
    #else
        return (await tryConnectTCP(host: host, port: port, timeout: timeout) != nil, nil)
    #endif
}

/// A single cheap request to a device's ECP port, used only to decide whether
/// it is reachable right now.
///
/// The body is not parsed; a status line is all the caller needs, which keeps
/// this affordable for a whole device list. Asking for `query/device-info`
/// rather than opening a socket means a reassigned DHCP lease reads as
/// offline.
func probeDeviceECP(location: String, timeout: TimeInterval) async -> (isOnline: Bool, networkName: String?) {
    guard let url = URL(string: "\(location)query/device-info") else {
        return (false, nil)
    }
    var request = URLRequest(
        url: url,
        cachePolicy: .reloadIgnoringLocalCacheData,
        timeoutInterval: timeout
    )
    request.httpMethod = "GET"

    do {
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { return (false, nil) }
        // 403 is a Roku refusing control from apps. It is very much powered on
        // and worth showing as such - the remote surfaces that refusal itself.
        let isOnline = (200...299).contains(http.statusCode) || http.statusCode == 403
        return (isOnline, isOnline ? xmlElementText("network-name", in: data) : nil)
    } catch {
        return (false, nil)
    }
}

/// The text of the first `<name>` element, found by search: the probe runs for
/// a whole device list and needs one field, not a parsed document.
func xmlElementText(_ name: String, in data: Data) -> String? {
    guard let text = String(data: data, encoding: .utf8),
        let open = text.range(of: "<\(name)>"),
        let close = text.range(of: "</\(name)>", range: open.upperBound..<text.endIndex)
    else { return nil }
    let value = text[open.upperBound..<close.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
    guard !value.isEmpty else { return nil }
    return value
        .replacingOccurrences(of: "&lt;", with: "<").replacingOccurrences(of: "&gt;", with: ">")
        .replacingOccurrences(of: "&quot;", with: "\"").replacingOccurrences(of: "&apos;", with: "'")
        .replacingOccurrences(of: "&amp;", with: "&")
}

extension View {
    /// Keeps the online dots for `deviceIds` fresh while this view is on screen.
    ///
    /// Pass `isActive: false` to stand down when backgrounded or off screen.
    func probingDeviceLiveness(_ deviceIds: [String], isActive: Bool = true) -> some View {
        task(id: "\(isActive)-\(deviceIds.joined(separator: "|"))") {
            guard isActive else { return }
            await DeviceLivenessMonitor.shared.probeContinually(deviceIds: deviceIds)
        }
    }
}

extension DevicePresence {
    /// Replaces the device's address under its name, or nil to keep the address.
    var statusText: String? {
        switch self {
        case .online, .offline:
            return nil
        case let .otherNetwork(lastNetwork?):
            return String(
                localized: "Not on this WiFi, last seen on \(lastNetwork)",
                comment: "Device status when the TV was last seen on another WiFi network, with that network's name"
            )
        case .otherNetwork(nil):
            return String(
                localized: "Not on this WiFi",
                comment: "Device status when the TV was last seen on another network"
            )
        case .vpn:
            return String(
                localized: "Can't reach TV, a VPN may be blocking it",
                comment: "Device status when the TV is unreachable while a VPN is on"
            )
        }
    }
}

/// The status mark beside a device name: a dot when online or offline, a
/// symbol when it is elsewhere or a VPN is in the way.
struct DevicePresenceIndicator: View {
    let presence: DevicePresence
    var size: CGFloat = 8

    var body: some View {
        switch presence {
        case .online, .offline:
            Circle()
                .fill(presence.isOnline ? Color.green : Color.secondary.opacity(0.5))
                .frame(width: size, height: size)
                .accessibilityLabel(presence.isOnline
                    ? String(localized: "Online", comment: "Accessibility label for a device's online status dot")
                    : String(localized: "Offline", comment: "Accessibility label for a device's offline status dot"))
        case .otherNetwork:
            symbol("wifi.exclamationmark")
        case .vpn:
            symbol("lock.shield")
        }
    }

    private func symbol(_ name: String) -> some View {
        Image(systemName: name)
            .font(.system(size: size + 3, weight: .semibold))
            .foregroundStyle(.orange)
            .frame(minWidth: size, minHeight: size)
            .accessibilityLabel(presence.statusText ?? "")
    }
}
