import Foundation

/// Wire format of the link a Roku Wi-Fi voice remote uses, UDP port 7700.
///
/// Every datagram is one message with an 18 byte header, integers big-endian:
///
///     0   u16  total length, header included
///     2   6    remote MAC (zero from the TV)
///     8   u16  message type
///     10  u32  sequence, echoed by the TV's ack
///     14  u8   1 from the TV, 0 from a remote
///     16  u8   audio cipher selector, 0 is clear
struct WifiRemotePacket: Equatable, Sendable {
    static let headerLength = 18

    enum Kind: UInt16, Sendable {
        case version = 0x0001
        case signal = 0x0003
        case key = 0x0004
        case battery = 0x0006
        case time = 0x000c
        case audio = 0x3001
        case ack = 0x1000
        case requestReport = 0x1001
        case microphone = 0x1006
    }

    var mac: [UInt8] = Array(repeating: 0, count: 6)
    var type: UInt16
    var sequence: UInt32
    var payload = Data()

    var kind: Kind? { Kind(rawValue: type) }

    init(mac: [UInt8], kind: Kind, sequence: UInt32, payload: Data = Data()) {
        self.mac = mac
        self.type = kind.rawValue
        self.sequence = sequence
        self.payload = payload
    }

    func encoded() -> Data {
        var data = Data(capacity: Self.headerLength + payload.count)
        data.appendBigEndian(UInt16(Self.headerLength + payload.count))
        data.append(contentsOf: mac.prefix(6))
        data.append(contentsOf: Array(repeating: 0, count: max(0, 6 - mac.count)))
        data.appendBigEndian(type)
        data.appendBigEndian(sequence)
        data.append(contentsOf: [0, 0, 0, 0])
        data.append(payload)
        return data
    }

    init?(decoding data: Data) {
        let bytes = [UInt8](data)
        guard bytes.count >= Self.headerLength else { return nil }
        let length = Int(bytes[0]) << 8 | Int(bytes[1])
        guard length >= Self.headerLength, length <= bytes.count else { return nil }
        mac = Array(bytes[2..<8])
        type = UInt16(bytes[8]) << 8 | UInt16(bytes[9])
        sequence = bytes[10..<14].reduce(0) { $0 << 8 | UInt32($1) }
        payload = Data(bytes[Self.headerLength..<length])
    }
}

/// The remote Roam presents itself as. The TV keeps one entry per MAC until
/// it restarts, so the MAC is made once per install and reused.
struct WifiRemoteIdentity: Equatable, Sendable {
    let mac: [UInt8]

    static let defaultsKey = "wifiRemoteMAC"

    /// Locally administered, so it cannot collide with a real remote.
    static func random() -> WifiRemoteIdentity {
        WifiRemoteIdentity(mac: [0x02, 0x52, 0x4f] + (0..<3).map { _ in UInt8.random(in: 0...255) })
    }

    static func stored(in defaults: UserDefaults = .standard) -> WifiRemoteIdentity {
        if let saved = defaults.array(forKey: defaultsKey) as? [Int], saved.count == 6 {
            return WifiRemoteIdentity(mac: saved.map { UInt8(truncatingIfNeeded: $0) })
        }
        let identity = random()
        defaults.set(identity.mac.map(Int.init), forKey: defaultsKey)
        return identity
    }

    /// The TV applies the feature bits of a version report only when its
    /// serial differs from the stored one, so it must not be empty.
    var serial: String {
        "ROAM" + mac.map { String(format: "%02X", $0) }.joined()
    }
}

enum WifiRemotePayload {
    /// The firmware string of a current Roku voice remote.
    static let firmware = "rtn.4052"
    /// Bit 2 of the feature word. Without it the TV shows its listening
    /// overlay on Search and never asks for audio.
    static let voiceCaptureFeature: UInt32 = 0x4
    static let searchKey: UInt8 = 0x40

    static func version(_ identity: WifiRemoteIdentity) -> Data {
        var payload = [UInt8](repeating: 0, count: 0x68)
        payload.replaceSubrange(0..<firmware.utf8.count, with: firmware.utf8)
        let serial = Array(identity.serial.utf8.prefix(16))
        payload.replaceSubrange(0x20..<(0x20 + serial.count), with: serial)
        payload.replaceSubrange(0x38..<0x3e, with: identity.mac)
        payload.replaceSubrange(0x48..<0x4c, with: voiceCaptureFeature.bigEndianBytes)
        return Data(payload)
    }

    static func signal(decibels: Int32 = -40) -> Data {
        Data(UInt32(bitPattern: decibels).bigEndianBytes)
    }

    /// Source 2 is the battery, then the level in millivolts.
    static func battery(millivolts: UInt16 = 3100) -> Data {
        Data([0, 2, 0, 0] + millivolts.bigEndianBytes)
    }

    static func time(_ date: Date) -> Data {
        Data(UInt64(max(0, date.timeIntervalSince1970 * 1000)).bigEndianBytes)
    }

    /// Code 0 is the release of whichever key is down.
    static func key(_ code: UInt8) -> Data {
        Data([0, code, 0, 0])
    }

    /// The report the TV asks for with a `requestReport` message.
    static func report(_ wanted: UInt16, identity: WifiRemoteIdentity, now: Date) -> (WifiRemotePacket.Kind, Data)? {
        switch WifiRemotePacket.Kind(rawValue: wanted) {
        case .version: (.version, version(identity))
        case .battery: (.battery, battery())
        case .time: (.time, time(now))
        default: nil
        }
    }

    /// True for the start command of a `microphone` message, false for stop.
    static func microphoneStarts(_ payload: Data) -> Bool {
        payload.first == 1
    }
}

extension FixedWidthInteger {
    fileprivate var bigEndianBytes: [UInt8] {
        withUnsafeBytes(of: bigEndian) { Array($0) }
    }
}

extension Data {
    fileprivate mutating func appendBigEndian<T: FixedWidthInteger>(_ value: T) {
        append(contentsOf: value.bigEndianBytes)
    }
}
