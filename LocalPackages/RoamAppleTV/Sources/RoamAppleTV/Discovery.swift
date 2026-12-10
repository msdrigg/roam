import Foundation
import Network
import Synchronization

/// Bonjour browsing for `_companion-link._tcp`.
///
/// The stable id is the TXT key `rpMRtID` (pyatv/helpers.py get_unique_id),
/// a UUID tvOS keeps across reboots and address changes. `rpBA` and `rpAD`
/// rotate, so they are not used. Services without `rpMRtID` fall back to
/// "name:<instance name>".
enum CompanionBrowser {
    static let serviceType = "_companion-link._tcp"

    struct Advert: Sendable, Hashable {
        var name: String
        var id: String
        var model: String?
    }

    static func advert(name: String, txt: [String: String]) -> Advert? {
        var lower: [String: String] = [:]
        for (k, v) in txt { lower[k.lowercased()] = v }
        let model = lower["rpmd"]
        let flags = lower["rpfl"].flatMap { UInt64($0.replacingOccurrences(of: "0x", with: ""), radix: 16) } ?? 0
        // rpFl bit 0x4000 marks PIN pairing support; Macs, iPads and HomePods lack it.
        let isAppleTV = model?.lowercased().hasPrefix("appletv") ?? (flags & 0x4000 != 0)
        guard isAppleTV else { return nil }
        let id = lower["rpmrtid"].flatMap { $0.isEmpty ? nil : $0 } ?? "name:\(name)"
        return Advert(name: name, id: id, model: model)
    }

    /// Opens and drops a TCP connection to learn the address behind a Bonjour endpoint.
    static func resolve(_ endpoint: NWEndpoint, timeout: TimeInterval = 4) async -> (host: String, port: UInt16)? {
        if let r = await resolve(endpoint, ipv4Only: true, timeout: timeout) { return r }
        return await resolve(endpoint, ipv4Only: false, timeout: timeout)
    }

    private static func resolve(_ endpoint: NWEndpoint, ipv4Only: Bool, timeout: TimeInterval) async -> (host: String, port: UInt16)? {
        let params = NWParameters.tcp
        if ipv4Only, let ip = params.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options {
            ip.version = .v4
        }
        let connection = NWConnection(to: endpoint, using: params)
        let queue = DispatchQueue(label: "RoamAppleTV.resolve")
        let done = Mutex(false)
        return await withCheckedContinuation { (cont: CheckedContinuation<(host: String, port: UInt16)?, Never>) in
            @Sendable func finish(_ value: (host: String, port: UInt16)?) {
                guard done.withLock({ d in defer { d = true }; return !d }) else { return }
                connection.cancel()
                cont.resume(returning: value)
            }
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if case .hostPort(let host, let port)? = connection.currentPath?.remoteEndpoint {
                        finish((hostString(host), port.rawValue))
                    } else {
                        finish(nil)
                    }
                case .failed, .cancelled, .waiting:
                    finish(nil)
                default:
                    break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout) { finish(nil) }
        }
    }

    static func hostString(_ host: NWEndpoint.Host) -> String {
        switch host {
        case .ipv4(let a): return a.rawValue.map(String.init).joined(separator: ".")
        case .ipv6(let a): return "\(a)"
        case .name(let n, _): return n
        @unknown default: return "\(host)"
        }
    }

    static func browse() -> AsyncStream<[AppleTVService]> {
        AsyncStream { continuation in
            let session = BrowseSession(continuation: continuation)
            continuation.onTermination = { _ in session.stop() }
            session.start()
        }
    }
}

private final class BrowseSession: Sendable {
    private struct State {
        var adverts: [NWEndpoint: CompanionBrowser.Advert] = [:]
        var resolved: [NWEndpoint: AppleTVService] = [:]
        var resolving: Set<NWEndpoint> = []
    }

    private let browser = NWBrowser(for: .bonjourWithTXTRecord(type: CompanionBrowser.serviceType, domain: "local."),
                                    using: .tcp)
    private let state = Mutex(State())
    private let continuation: AsyncStream<[AppleTVService]>.Continuation

    init(continuation: AsyncStream<[AppleTVService]>.Continuation) {
        self.continuation = continuation
    }

    func start() {
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            self?.update(results)
        }
        browser.stateUpdateHandler = { [weak self] state in
            if case .failed = state { self?.continuation.finish() }
        }
        browser.start(queue: DispatchQueue(label: "RoamAppleTV.browse"))
    }

    func stop() {
        browser.cancel()
    }

    private func update(_ results: Set<NWBrowser.Result>) {
        var current: [NWEndpoint: CompanionBrowser.Advert] = [:]
        for result in results {
            guard case .service(let name, _, _, _) = result.endpoint else { continue }
            var txt: [String: String] = [:]
            if case .bonjour(let record) = result.metadata { txt = record.dictionary }
            if let advert = CompanionBrowser.advert(name: name, txt: txt) { current[result.endpoint] = advert }
        }
        let toResolve: [(NWEndpoint, CompanionBrowser.Advert)] = state.withLock { s in
            s.adverts = current
            s.resolved = s.resolved.filter { current[$0.key] != nil }
            let fresh = current.filter { s.resolved[$0.key] == nil && !s.resolving.contains($0.key) }
            s.resolving.formUnion(fresh.keys)
            return fresh.map { ($0.key, $0.value) }
        }
        publish()
        for (endpoint, advert) in toResolve {
            Task {
                let address = await CompanionBrowser.resolve(endpoint)
                self.state.withLock { s in
                    s.resolving.remove(endpoint)
                    guard let address, s.adverts[endpoint] != nil else { return }
                    s.resolved[endpoint] = AppleTVService(id: advert.id, name: advert.name, host: address.host,
                                                          port: address.port, model: advert.model)
                }
                self.publish()
            }
        }
    }

    private func publish() {
        let services = state.withLock { s in
            var byID: [String: AppleTVService] = [:]
            for service in s.resolved.values where byID[service.id] == nil { byID[service.id] = service }
            return byID.values.sorted { ($0.name, $0.id) < ($1.name, $1.id) }
        }
        continuation.yield(services)
    }
}
