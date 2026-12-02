#if !os(watchOS) || !WIDGET
import Foundation
import os

/// The bytes the ECP framer appends to a TV's auth challenge before hashing.
struct ECPAuthKey: Sendable, Equatable, CustomStringConvertible {
    enum Source: Sendable, Equatable {
        case builtIn
        case map(version: Int)
    }

    let seed: Data
    let source: Source

    /// Never includes the key itself, so it is safe to log.
    var description: String {
        switch source {
        case .builtIn: "built-in key"
        case let .map(version): "key map v\(version)"
        }
    }

    /// Keys from the backend map are final: appended to the challenge as is.
    init(mapKey: String, version: Int) {
        self.seed = Data(mapKey.utf8)
        self.source = .map(version: version)
    }

    private init(seed: Data, source: Source) {
        self.seed = seed
        self.source = source
    }

    /// The key Roku firmware below 14.5 expects, from the official app.
    static let builtIn = ECPAuthKey(
        seed: Data(builtInConstant.utf8.map { charTransform($0, 9) }),
        source: .builtIn
    )

    private static let builtInConstant = "95E610D0-7C29-44EF-FB0F-97F1FCE4C297"

    private static func charTransform(_ var1: UInt8, _ var2: UInt8) -> UInt8 {
        var var3: UInt8
        if var1 >= UInt8(ascii: "0"), var1 <= UInt8(ascii: "9") {
            var3 = var1 - UInt8(ascii: "0")
        } else if var1 >= UInt8(ascii: "A"), var1 <= UInt8(ascii: "F") {
            var3 = var1 - UInt8(ascii: "A") + 10
        } else {
            return var1
        }

        var var2 = (15 - var3 + var2) & 15
        if var2 < 10 {
            var2 += UInt8(ascii: "0")
        } else {
            var2 = var2 + UInt8(ascii: "A") - 10
        }

        return var2
    }
}

/// A dotted Roku firmware version such as `16.0.4`, compared numerically with
/// missing trailing components read as zero.
struct FirmwareVersion: Comparable, Sendable, CustomStringConvertible {
    let components: [Int]

    /// Reads the leading numeric components and stops at the first one that
    /// has none, so `15.1.4 build 1234` parses as `15.1.4`.
    init?(_ text: String) {
        var components: [Int] = []
        for part in text.trimmingCharacters(in: .whitespaces).split(separator: ".", omittingEmptySubsequences: false) {
            let digits = part.prefix { $0.isASCII && $0.isNumber }
            guard !digits.isEmpty, let value = Int(digits) else {
                break
            }
            components.append(value)
            if digits.count != part.count {
                break
            }
        }
        guard !components.isEmpty else {
            return nil
        }
        self.components = components
    }

    var description: String {
        components.map(String.init).joined(separator: ".")
    }

    private static func compare(_ lhs: FirmwareVersion, _ rhs: FirmwareVersion) -> Int {
        for index in 0..<max(lhs.components.count, rhs.components.count) {
            let left = index < lhs.components.count ? lhs.components[index] : 0
            let right = index < rhs.components.count ? rhs.components[index] : 0
            if left != right {
                return left < right ? -1 : 1
            }
        }
        return 0
    }

    static func == (lhs: FirmwareVersion, rhs: FirmwareVersion) -> Bool {
        compare(lhs, rhs) == 0
    }

    static func < (lhs: FirmwareVersion, rhs: FirmwareVersion) -> Bool {
        compare(lhs, rhs) < 0
    }
}

/// The map served by the backend's `/v3/ecp/auth-keys`.
struct ECPAuthKeyMap: Codable, Sendable, Equatable {
    /// `minFirmware <= version < maxFirmware`, with a nil bound left open.
    struct Range: Codable, Sendable, Equatable {
        let minFirmware: String?
        let maxFirmware: String?
        let key: String

        enum CodingKeys: String, CodingKey {
            case minFirmware = "min_firmware"
            case maxFirmware = "max_firmware"
            case key
        }

        /// Nil when a bound is present but unparseable, so a bad entry never
        /// matches rather than matching everything.
        private var bounds: (min: FirmwareVersion?, max: FirmwareVersion?)? {
            let min = minFirmware.map(FirmwareVersion.init)
            let max = maxFirmware.map(FirmwareVersion.init)
            if case .some(.none) = min { return nil }
            if case .some(.none) = max { return nil }
            return (min ?? nil, max ?? nil)
        }

        func contains(_ version: FirmwareVersion) -> Bool {
            guard let bounds, !key.isEmpty else {
                return false
            }
            if let min = bounds.min, version < min {
                return false
            }
            if let max = bounds.max, version >= max {
                return false
            }
            return true
        }

        fileprivate var lowerBound: FirmwareVersion? {
            bounds?.min
        }

        fileprivate var isUsable: Bool {
            bounds != nil && !key.isEmpty
        }
    }

    let version: Int
    let keys: [Range]

    func range(for version: FirmwareVersion) -> Range? {
        keys.first { $0.contains(version) }
    }

    /// The range for the newest firmware, tried when the TV's firmware is
    /// unknown and the built-in key was refused.
    var newestRange: Range? {
        keys.filter(\.isUsable).max { lhs, rhs in
            switch (lhs.lowerBound, rhs.lowerBound) {
            case let (.some(left), .some(right)): left < right
            case (.none, .some): true
            case (.some, .none), (.none, .none): false
            }
        }
    }

    /// Keys to try in order: the one the firmware calls for, then the other
    /// candidate if the TV answers 601.
    func candidates(firmware: String?) -> [ECPAuthKey] {
        let builtIn = ECPAuthKey.builtIn
        let preferred = firmware.flatMap(FirmwareVersion.init).flatMap(range(for:))
        let ordered: [ECPAuthKey]
        if let preferred {
            ordered = [ECPAuthKey(mapKey: preferred.key, version: version), builtIn]
        } else if let newest = newestRange {
            ordered = [builtIn, ECPAuthKey(mapKey: newest.key, version: version)]
        } else {
            ordered = [builtIn]
        }
        return ordered.reduce(into: []) { result, key in
            if !result.contains(where: { $0.seed == key.seed }) {
                result.append(key)
            }
        }
    }
}

/// Shared between an `ECPWebsocketClient` and the framer of one connection,
/// so the client can see what the TV offered after the framer fails.
final class ECPAuthOutcome: Sendable {
    private let methods = OSAllocatedUnfairLock<[String]?>(initialState: nil)

    var offeredMethods: [String]? {
        methods.withLock { $0 }
    }

    func record(offeredMethods: [String]?) {
        methods.withLock { $0 = offeredMethods }
    }

    /// Absent or empty means older firmware, which always took `client-id`.
    static func offersClientID(_ methods: [String]?) -> Bool {
        guard let methods, !methods.isEmpty else {
            return true
        }
        return methods.contains("client-id")
    }
}

/// The name the TV shows for this remote. iOS has returned only the model
/// from `UIDevice.name` since iOS 16, and `UIDevice` is main-actor isolated, so
/// the family is read from the hardware identifier instead.
enum ECPClientName {
    static let current: String = {
        #if os(macOS)
        if let name = Host.current().localizedName, !name.isEmpty {
            return name
        }
        return "Mac"
        #elseif os(visionOS)
        return "Apple Vision Pro"
        #elseif os(watchOS)
        return "Apple Watch"
        #else
        let machine = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] ?? hardwareIdentifier()
        return machine.hasPrefix("iPad") ? "iPad" : "iPhone"
        #endif
    }()

    private static func hardwareIdentifier() -> String {
        var size = 0
        sysctlbyname("hw.machine", nil, &size, nil, 0)
        var buffer = [CChar](repeating: 0, count: max(size, 1))
        sysctlbyname("hw.machine", &buffer, &size, nil, 0)
        let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        return String(bytes: bytes, encoding: .utf8) ?? ""
    }
}
#endif
