import Foundation
import Network
import os.log

public func openApp(location: String, app: String) async throws {
    let launchURL = "\(location)launch/\(app)"
    guard let url = URL(string: launchURL) else {
        Log.connection.error("Unable to open app due to bad url `\(launchURL, privacy: .public)`")
        throw APIError.badURLError(launchURL)
    }

    var request = URLRequest(url: url, timeoutInterval: 3)
    request.httpMethod = "POST"

    let (data, response) = try await URLSession.shared.data(for: request)
    try validateECPResponse(response, data: data, endpoint: launchURL)
    Log.connection.notice("Opened app \(app, privacy: .public) with location \(location, privacy: .public)")
}

/// Outcome of a single ECP keypress.
///
/// A device answering 403 is refusing control from apps outright, which the user can fix
/// in the Roku's own settings. That is worth keeping distinct from a device that is
/// unreachable or failing for some other reason, because only one of them is actionable.
public enum KeypressResult {
    case sent
    case controlBlockedByDevice
    case failed
}

@discardableResult
private func powerToggleDeviceStateless(location: String, macs: [String], wake: Bool) async -> KeypressResult {
    Log.connection.notice("Toggling power for device \(location, privacy: .public)")

    // Attempt checking the device power mode
    Log.connection.notice("Attempting to power toggle device with api first")

    let toggleResult = await internalSendKeyToDevice(
        location: location,
        rawKey: RemoteButton.power.apiValue!,
        timeout: 1.1
    )
    if toggleResult != .sent && !wake {
        return toggleResult
    } else if toggleResult != .sent {
        let interfaces = await allAddressedInterfaces().filter{ iface in
            return (iface.flags & UInt32(IFF_UP) != 0) && (iface.flags & UInt32(IFF_RUNNING) != 0) && iface.nwInterface != nil
        }
        let interfaceNames = interfaces.map(\.name)

        Log.connection.notice("API toggle failed, trying to WOL to macs \(String(describing: macs), privacy: .public) on interfaces \(interfaceNames, privacy: .public)")

        for mac in macs {
            for iface in interfaces {
                Log.connection.notice("Sending wol packet to \(mac, privacy: .public) with interface \(iface.name, privacy: .public)")
                await wakeOnLAN(macAddress: mac, interface: iface.nwInterface)
            }
            if interfaces.count == 0 {
                Log.connection.notice("Sending wol packet to \(mac, privacy: .public) with no interface")
                await wakeOnLAN(macAddress: mac, interface: nil)
            }
        }

        // A device that answered 403 is awake and refusing control, so the magic packet
        // it just ignored was never going to help. Report the refusal instead.
        return toggleResult == .controlBlockedByDevice ? .controlBlockedByDevice : .sent
    } else {
        Log.connection.notice("API toggle suceeded!")
        return .sent
    }
}

/// `wake: false` skips the Wake-on-LAN fallback, so a power press that reached
/// nothing reports `.failed` rather than `.sent`.
public func sendKeyToDeviceRawNotRecommended(location: String, key: String, macs: [String], wake: Bool = true) async -> KeypressResult {
    if key == RemoteButton.power.apiValue {
        Log.connection.notice("Toggling power on device \(location, privacy: .public) with mac \(String(describing: macs), privacy: .public)")
        return await powerToggleDeviceStateless(location: location, macs: macs, wake: wake)
    } else {
        Log.connection.notice("Sending key to device \(key, privacy: .public)")
        return await internalSendKeyToDevice(location: location, rawKey: key)
    }
}

private func internalSendKeyToDevice(location: String, rawKey: String, timeout: TimeInterval? = nil) async -> KeypressResult {
    let keypressURL = "\(location)/keypress/\(rawKey)"
    guard let url = URL(string: keypressURL) else {
        Log.connection.error("Unable to send key due to bad url url `\(keypressURL, privacy: .public)`")
        return .failed
    }
    var request = URLRequest(url: url, timeoutInterval: timeout ?? 3)
    request.httpMethod = "POST"

    do {
        let (data, response) = try await URLSession.shared.data(for: request)
        try validateECPResponse(response, data: data, endpoint: keypressURL)
        Log.connection.notice("Sent \(rawKey, privacy: .public) to \(location, privacy: .public)")
        return .sent
    } catch let error as APIError where error.isControlBlockedByDevice {
        Log.connection.error(
            "Refused \(rawKey, privacy: .public) at \(location, privacy: .public): device is blocking control from apps"
        )
        return .controlBlockedByDevice
    } catch {
        Log.connection.error("Error sending \(rawKey, privacy: .public) to \(location, privacy: .public): \(error, privacy: .public)")
        return .failed
    }
}

/// One action over plain HTTP ECP, as the watch sends it.
func directECPAction(_ action: ECPRelayAction, location: String, macs: [String]) async -> ECPDirectResult {
    switch action {
    case let .keypress(key):
        // watchOS only allows the UDP broadcast during an audio session (TN3135),
        // so the watch app leaves Wake-on-LAN to the phone relay.
        #if os(watchOS) && !WIDGET
        let wake = false
        #else
        let wake = true
        #endif
        switch await sendKeyToDeviceRawNotRecommended(location: location, key: key, macs: macs, wake: wake) {
        case .sent: return .sent
        case .controlBlockedByDevice: return .refused
        case .failed: return .failed
        }
    case let .launch(appId):
        do {
            try await openApp(location: location, app: appId)
            return .sent
        } catch let error as APIError where error.isControlBlockedByDevice {
            return .refused
        } catch {
            return .failed
        }
    }
}

public func sendWolToDevice(macs: [String]) async {
    let interfaces = await allAddressedInterfaces().filter{ iface in
        return (iface.flags & UInt32(IFF_UP) != 0) && (iface.flags & UInt32(IFF_RUNNING) != 0) && iface.nwInterface != nil
    }
    let interfaceNames = interfaces.map(\.name)

    Log.connection.notice("Trying to WOL to macs \(String(describing: macs), privacy: .public) on interfaces \(interfaceNames, privacy: .public)")

    for mac in macs {
        for iface in interfaces {
            Log.connection.notice("Sending wol packet to \(mac, privacy: .public) with interface \(iface.name, privacy: .public)")
            await wakeOnLAN(macAddress: mac, interface: iface.nwInterface)
        }
        if interfaces.count == 0 {
            Log.connection.notice("Sending wol packet to \(mac, privacy: .public) with no interface")
            await wakeOnLAN(macAddress: mac, interface: nil)
        }
    }
}

@discardableResult
private func wakeOnLAN(macAddress: String, interface: NWInterface?) async -> Bool {
    let host = NWEndpoint.Host("255.255.255.255")
    let port = NWEndpoint.Port(rawValue: 9)!
    let parameters = NWParameters.udp
    if let interface {
        parameters.requiredInterface = interface
    }
    let connection = NWConnection(host: host, port: port, using: parameters)

    let packet: Data? = {
        var packet = Data()
        // Create the header with 6 bytes of FF
        for _ in 0 ..< 6 {
            packet.append(0xFF)
        }

        // Parse MAC address and append it 16 times to the packet
        let macBytes = macAddress.split(separator: ":").compactMap { UInt8($0, radix: 16) }
        guard macBytes.count == 6 else {
            Log.connection.error("Invalid MAC address")
            return nil
        }

        for _ in 0 ..< 16 {
            packet.append(contentsOf: macBytes)
        }
        return packet
    }()

    guard let packet else {
        return false
    }

    let timeout = DispatchTime.now() + .seconds(5) // Set a 5-second timeout
    let statusStream = AsyncStream { continuation in
        // Start a timer to handle timeout
        DispatchQueue.network.asyncAfter(deadline: timeout) {
            continuation.yield(false)
            connection.cancel()
        }

        connection.stateUpdateHandler = { state in
            if state == .ready {
                connection.send(content: packet, completion: NWConnection.SendCompletion.contentProcessed { error in
                    if let error {
                        Log.connection.error("Error sending WOL packet for MAC \(macAddress, privacy: .public): \(error, privacy: .public)")
                    } else {
                        Log.connection.notice("Sent WOL packet for address \(macAddress, privacy: .public)")
                    }
                    connection.cancel()
                    continuation.yield(true)
                })
            } else {
                switch state {
                case .failed:
                    continuation.yield(false)
                case .cancelled:
                    continuation.yield(false)
                default:
                    return
                }
            }
        }
        connection.start(queue: .network)
    }

    var iterator = statusStream.makeAsyncIterator()
    let canSendPacket = await iterator.next() ?? false

    if !canSendPacket {
        Log.connection.error("Unable to send WOL packet within 5 sec")
    }
    return canSendPacket
}
