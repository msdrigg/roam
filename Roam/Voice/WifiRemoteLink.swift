import Darwin
import Foundation

/// Plays a Wi-Fi remote for one TV over UDP 7700 (`WifiRemotePacket`).
///
/// The TV listens only on its Wi-Fi Direct address, which is the same on
/// every Roku, so a datagram gets there only when the network routes that
/// address to the TV (a static route on the router or on this machine). The
/// TV answers from its LAN address to port 7700 on the sender, whatever port
/// the datagram came from, so the socket binds 7700 and accepts datagrams
/// from the TV's LAN address alone. With two Rokus and one route, that check
/// is what stops a command for one reaching the other.
final class WifiRemoteLink: @unchecked Sendable {
    static let port: UInt16 = 7700
    /// 172.29.243.225, assembled at run time so the address is not a string
    /// in the binary.
    static let directAddress = [172, 29, 243, 225].map(String.init).joined(separator: ".")

    enum LinkError: Error, Equatable {
        case hostIsNotIPv4
        case socketFailed(Int32)
        case portInUse(Int32)
    }

    let identity: WifiRemoteIdentity
    private let descriptor: Int32
    private let tvAddress: in_addr_t
    private var destination: sockaddr_in
    private let reader: DispatchSourceRead
    private let lock = NSLock()
    private var sequence: UInt32
    private var acked: Set<UInt32> = []
    private var microphoneOpen = false
    private var lastInbound: ContinuousClock.Instant?
    private var closed = false

    /// - Parameter host: the TV's LAN address, dotted IPv4.
    init(host: String, identity: WifiRemoteIdentity, destination: String = WifiRemoteLink.directAddress) throws {
        var lan = in_addr()
        var direct = in_addr()
        guard inet_pton(AF_INET, host, &lan) == 1, inet_pton(AF_INET, destination, &direct) == 1 else {
            throw LinkError.hostIsNotIPv4
        }
        self.identity = identity
        tvAddress = lan.s_addr
        self.destination = sockaddr_in()
        self.destination.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        self.destination.sin_family = sa_family_t(AF_INET)
        self.destination.sin_port = Self.port.bigEndian
        self.destination.sin_addr = direct
        // The TV keeps no sequence state between restarts of the remote, and
        // a clock-based start keeps acks of an earlier run from matching.
        sequence = UInt32(truncatingIfNeeded: Int(Date().timeIntervalSince1970 * 10))

        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { throw LinkError.socketFailed(errno) }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        var local = sockaddr_in()
        local.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        local.sin_family = sa_family_t(AF_INET)
        local.sin_port = Self.port.bigEndian
        let bound = withUnsafePointer(to: &local) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0 else {
            let code = errno
            Darwin.close(fd)
            throw LinkError.portInUse(code)
        }
        descriptor = fd
        reader = DispatchSource.makeReadSource(fileDescriptor: fd, queue: DispatchQueue(label: "com.msdrigg.roam.wifi-remote"))
        reader.setEventHandler { [weak self] in self?.drain() }
        reader.setCancelHandler { Darwin.close(fd) }
        reader.resume()
    }

    deinit {
        close()
    }

    func close() {
        let wasOpen = lock.withLock {
            defer { closed = true }
            return !closed
        }
        if wasOpen { reader.cancel() }
    }

    var isMicrophoneOpen: Bool {
        lock.withLock { microphoneOpen }
    }

    // MARK: - Session steps

    /// Sends a signal report and waits for the TV's ack. An ack proves the
    /// route exists and that the TV speaks this protocol.
    func hello(attempts: Int = 2, timeout: Duration = .milliseconds(300)) async -> Bool {
        for _ in 0..<attempts {
            let sent = send(.signal, WifiRemotePayload.signal())
            if await wait(timeout, until: { self.lock.withLock { self.acked.contains(sent) } }) { return true }
        }
        return false
    }

    /// Waits until the TV has stopped asking for reports. A new remote gets
    /// a version request, and the voice feature bit in the answer has to
    /// land before Search is pressed.
    func settle(quiet: Duration = .milliseconds(150), limit: Duration = .milliseconds(1500)) async {
        _ = await wait(limit) {
            let last = self.lock.withLock { self.lastInbound }
            return last.map { ContinuousClock.now - $0 >= quiet } ?? true
        }
    }

    /// Presses and holds Search. True once the TV asks for microphone audio.
    func pressSearch(timeout: Duration = .milliseconds(1500)) async -> Bool {
        send(.key, WifiRemotePayload.key(WifiRemotePayload.searchKey))
        return await wait(timeout) { self.isMicrophoneOpen }
    }

    /// 16 kHz mono signed 16 bit little-endian PCM, sent in the clear.
    func send(audio: Data) {
        send(.audio, audio)
    }

    /// Releases Search. True once the TV has closed the microphone.
    @discardableResult
    func releaseSearch(timeout: Duration = .seconds(1)) async -> Bool {
        send(.key, WifiRemotePayload.key(0))
        return await wait(timeout) { !self.isMicrophoneOpen }
    }

    // MARK: - Socket

    @discardableResult
    private func send(_ kind: WifiRemotePacket.Kind, _ payload: Data) -> UInt32 {
        let (number, open): (UInt32, Bool) = lock.withLock {
            sequence &+= 1
            return (sequence, !closed)
        }
        guard open else { return number }
        let datagram = WifiRemotePacket(mac: identity.mac, kind: kind, sequence: number, payload: payload).encoded()
        var destination = destination
        datagram.withUnsafeBytes { bytes in
            withUnsafePointer(to: &destination) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    _ = sendto(descriptor, bytes.baseAddress, bytes.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        return number
    }

    private func drain() {
        var buffer = [UInt8](repeating: 0, count: 2048)
        while true {
            var from = sockaddr_in()
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let count = withUnsafeMutablePointer(to: &from) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    recvfrom(descriptor, &buffer, buffer.count, 0, $0, &length)
                }
            }
            guard count > 0 else { return }
            guard from.sin_addr.s_addr == tvAddress,
                let packet = WifiRemotePacket(decoding: Data(buffer[0..<count]))
            else { continue }
            receive(packet)
        }
    }

    private func receive(_ packet: WifiRemotePacket) {
        lock.withLock {
            lastInbound = .now
            switch packet.kind {
            case .ack: acked.insert(packet.sequence)
            case .microphone: microphoneOpen = WifiRemotePayload.microphoneStarts(packet.payload)
            default: break
            }
        }
        guard packet.kind == .requestReport, packet.payload.count >= 2 else { return }
        let wanted = UInt16(packet.payload[packet.payload.startIndex]) << 8
            | UInt16(packet.payload[packet.payload.startIndex + 1])
        if let (kind, payload) = WifiRemotePayload.report(wanted, identity: identity, now: Date()) {
            send(kind, payload)
        }
    }

    private func wait(_ timeout: Duration, until condition: @Sendable () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            guard ContinuousClock.now < deadline, !Task.isCancelled else { return condition() }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return true
    }
}

/// Remembers, per TV address, whether the Wi-Fi remote link worked, so a TV
/// without the route costs one short probe now and then instead of one per
/// command.
final class WifiRemoteAvailability: @unchecked Sendable {
    static let shared = WifiRemoteAvailability()
    /// How long a failed probe keeps a TV on the other voice route.
    static let retryAfter: TimeInterval = 600

    private let lock = NSLock()
    private var failedAt: [String: Date] = [:]
    private var worked: Set<String> = []

    func shouldTry(_ host: String, now: Date = Date()) -> Bool {
        lock.withLock {
            guard let failed = failedAt[host] else { return true }
            return now.timeIntervalSince(failed) >= Self.retryAfter
        }
    }

    func hasWorked(_ host: String) -> Bool {
        lock.withLock { worked.contains(host) }
    }

    func record(_ host: String, works: Bool, now: Date = Date()) {
        lock.withLock {
            if works {
                worked.insert(host)
                failedAt[host] = nil
            } else {
                worked.remove(host)
                failedAt[host] = now
            }
        }
    }
}
