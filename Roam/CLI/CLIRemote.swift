#if os(macOS)
import Foundation

struct CLITarget {
    var name: String
    var id: String?
    var location: String
    var macs: [String]
    var firmware: String?
    var model: String?
    var rtcpPort: UInt16?
    var saved: Bool
    var device: Device?

    init(device: Device) {
        self.device = device
        name = device.name
        id = device.udn
        location = Self.normalized(device.location)
        macs = device.macs()
        firmware = device.softwareVersion
        model = device.modelNumber ?? device.friendlyModelName
        rtcpPort = device.rtcpPort
        saved = true
    }

    init(host: String) {
        name = host
        location = Self.normalized(host)
        macs = []
        saved = false
    }

    var host: String {
        URL(string: location)?.host() ?? location
    }

    static func normalized(_ raw: String) -> String {
        var value = raw.trimmingCharacters(in: .whitespaces)
        if !value.contains("://") {
            value = "http://" + value
        }
        if var components = URLComponents(string: value), components.port == nil {
            components.port = 8060
            value = components.string ?? value
        }
        return value.hasSuffix("/") ? value : value + "/"
    }
}

struct ECPReply {
    var body: Data
    var contentType: String?

    var text: String { String(bytes: body, encoding: .utf8) ?? "" }

    func xml() throws -> XMLElement { try ECPXML.document(body) }
}

/// One device's connection for the life of a CLI run. Prefers the authenticated ECP session the
/// app uses, which newer firmware requires for most requests, and falls back to plain HTTP ECP
/// when the session cannot connect.
@MainActor
final class CLIRemote {
    let target: CLITarget
    private let options: CLIOptions
    private var client: ECPWebsocketClient?
    private var sessionError: String?
    /// Every notification the session receives, for `roam watch`.
    let notifications: AsyncStream<ECPNotification>
    private let notify: AsyncStream<ECPNotification>.Continuation

    init(target: CLITarget, options: CLIOptions) {
        self.target = target
        self.options = options
        (notifications, notify) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(256))
    }

    var transport: String {
        client != nil ? "ecp-session" : "http"
    }

    func session() async -> ECPWebsocketClient? {
        if let client { return client }
        if sessionError != nil || options.forceHTTP { return nil }
        guard let url = URL(string: target.location) else {
            sessionError = "bad location \(target.location)"
            return nil
        }
        let notify = notify
        let client = ECPWebsocketClient(
            location: url, macs: target.macs, firmware: target.firmware, model: target.model,
            notificationHandler: { notify.yield($0) })
        await client.start()
        let deadline = ContinuousClock.now + .seconds(options.connectTimeout)
        while await client.state != .connected {
            if ContinuousClock.now >= deadline {
                await client.shutdown()
                sessionError = "the ECP session did not connect within \(Int(options.connectTimeout))s"
                options.note("\(target.name): \(sessionError ?? ""), using HTTP ECP")
                return nil
            }
            try? await Task.sleep(for: .milliseconds(40))
        }
        self.client = client
        return client
    }

    func requireSession(for feature: String) async throws -> ECPWebsocketClient {
        if let client = await session() { return client }
        let reason = options.forceHTTP ? "--http was given" : (sessionError ?? "it is unavailable")
        throw CLIError.device("\(feature) needs the ECP session to \(target.name), and \(reason)")
    }

    func close() async {
        await client?.shutdown()
        client = nil
    }

    /// Sends an ECP-2 request by name. Parameters go out as `param-<name>`.
    @discardableResult
    func request(_ name: String, _ params: [String: String] = [:], timeout: TimeInterval? = nil) async throws -> ECPReply {
        let timeout = timeout ?? options.requestTimeout
        if let client = await session() {
            do {
                let response = try await client.sendCommand(
                    .custom(CustomRequest(request: name, requestId: "", customParams: params)), timeout: timeout)
                guard case .base(let base) = response else { throw CLIError(message: "Unreadable reply to \(name)") }
                return ECPReply(body: base.contentData ?? Data(), contentType: base.contentType)
            } catch let error as ECPWebsocketClient.ECPError {
                throw Self.describe(error, request: name, device: target.name)
            }
        }
        return try await http(name, params, timeout: timeout)
    }

    func pressKey(_ key: String) async throws {
        try await request("key-press", ["key": key])
    }

    func launch(_ channelId: String, params: [String: String]) async throws {
        if let client = await session() {
            do {
                try await client.launchApp(channelId, params: params.isEmpty ? nil : params)
            } catch let error as ECPWebsocketClient.ECPError {
                throw Self.describe(error, request: "launch", device: target.name)
            }
            return
        }
        _ = try await http("launch", params.merging(["channel-id": channelId]) { a, _ in a }, timeout: options.requestTimeout)
    }

    private static func describe(_ error: ECPWebsocketClient.ECPError, request: String, device: String) -> CLIError {
        switch error {
        case .requestFailed("timeout"):
            return CLIError(message: "\(device) did not answer \(request) in time")
        case .requestFailed(let status):
            let hint = status == "403" ? " (the TV is refusing control from apps, check Settings > System > Advanced system settings > Control by mobile apps)" : ""
            return CLIError(message: "\(device) answered \(status) to \(request)\(hint)")
        case .connectionFailed:
            return CLIError.device("Lost the connection to \(device) during \(request)")
        default:
            return CLIError(message: "\(request) failed: \(error)")
        }
    }

    private func http(_ name: String, _ params: [String: String], timeout: TimeInterval) async throws -> ECPReply {
        var params = params
        let path: String
        let method: String
        switch name {
        case "key-press", "key-down", "key-up":
            guard let key = params.removeValue(forKey: "key") else { throw CLIError.usage("\(name) needs key=<KEY>") }
            path = name.replacingOccurrences(of: "-", with: "") + "/" + Self.pathEscape(key)
            method = "POST"
        case "launch":
            guard let channel = params.removeValue(forKey: "channel-id") else { throw CLIError.usage("launch needs channel-id=<ID>") }
            path = "launch/" + Self.pathEscape(channel)
            method = "POST"
        case "query-icon":
            guard let channel = params.removeValue(forKey: "channel-id") else { throw CLIError.usage("query-icon needs channel-id=<ID>") }
            path = "query/icon/" + Self.pathEscape(channel)
            method = "GET"
        case let query where query.hasPrefix("query-"):
            path = "query/" + query.dropFirst("query-".count)
            method = "GET"
        default:
            throw CLIError.device(
                "\(name) needs the ECP session to \(target.name), and \(options.forceHTTP ? "--http was given" : sessionError ?? "it is unavailable")")
        }
        var components = URLComponents(string: target.location + path)
        if !params.isEmpty {
            components?.queryItems = params.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        }
        guard let url = components?.url else { throw CLIError.usage("Bad request path \(path)") }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = method
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            try validateECPResponse(response, data: data, endpoint: url.absoluteString)
            return ECPReply(body: data, contentType: (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Type"))
        } catch let error as APIError where error.isControlBlockedByDevice {
            throw CLIError(message: "\(target.name) refused \(name): control by mobile apps is turned off on the device")
        } catch let error as APIError {
            throw CLIError(message: "\(target.name) rejected \(name): \(error)")
        } catch {
            throw CLIError.device("Could not reach \(target.name) at \(target.host): \(error.localizedDescription)")
        }
    }

    private static func pathEscape(_ value: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "_-.")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }
}
#endif
