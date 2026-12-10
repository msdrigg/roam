import Foundation
import RoamAppleTV

struct SavedPairing: Codable {
    var service: AppleTVService
    var credentials: AppleTVCredentials
}

let usage = """
    usage:
      atvctl scan [--duration <seconds>]
      atvctl pair <name-or-id> --out <file> [--client-name <name>]
      atvctl --creds <file> press <button> [tap|double|hold]
      atvctl --creds <file> swipe up|down|left|right
      atvctl --creds <file> text-get | text-set <s> | text-append <s> | text-clear
      atvctl --creds <file> apps
      atvctl --creds <file> launch <bundleID|url>
      atvctl --creds <file> power on|off|status
      atvctl --creds <file> watch

    buttons: \(AppleTVButton.allCases.map(\.rawValue).joined(separator: " "))
    """

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

func describe(_ error: Error) -> String {
    guard let e = error as? AppleTVError else { return "\(error)" }
    switch e {
    case .notImplemented: return "not implemented"
    case .connectionFailed(let m): return "connection failed: \(m)"
    case .wrongPIN: return "wrong PIN"
    case .pairingFailed(let m): return "pairing failed: \(m)"
    case .backOff(let seconds): return "Apple TV refused pairing: too many attempts" + (seconds.map { ", retry in \($0)s" } ?? "")
    case .busy: return "Apple TV is busy pairing with another device"
    case .notPaired: return "not paired (credentials rejected by the Apple TV)"
    case .timeout: return "timed out"
    case .protocolError(let m): return "protocol error: \(m)"
    }
}

var args = Array(CommandLine.arguments.dropFirst())

@MainActor func option(_ name: String) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    let value = args[i + 1]
    args.removeSubrange(i...(i + 1))
    return value
}

let credsPath = option("--creds")
let outPath = option("--out")
let clientName = option("--client-name") ?? "Roam (atvctl)"
let duration = option("--duration").flatMap(TimeInterval.init) ?? 4

guard let command = args.first else { fail(usage) }
let rest = Array(args.dropFirst())

@MainActor func find(_ query: String) async -> AppleTVService {
    let services = await AppleTVDiscovery.scan(duration: duration)
    let match = services.first { $0.id.caseInsensitiveCompare(query) == .orderedSame }
        ?? services.first { $0.name.caseInsensitiveCompare(query) == .orderedSame }
    guard let match else {
        fail("No Apple TV named or with id \"\(query)\". Seen: \(services.map(\.name).joined(separator: ", "))")
    }
    return match
}

@MainActor func loadPairing() -> SavedPairing {
    guard let credsPath else { fail("This command needs --creds <file>\n\n" + usage) }
    do {
        return try JSONDecoder().decode(SavedPairing.self, from: Data(contentsOf: URL(fileURLWithPath: credsPath)))
    } catch {
        fail("Could not read \(credsPath): \(error)")
    }
}

@MainActor func run() async throws {
    switch command {
    case "scan":
        let services = await AppleTVDiscovery.scan(duration: duration)
        if services.isEmpty { print("No Apple TVs found") }
        for s in services {
            print("\(s.name)\tid=\(s.id)\t\(s.host):\(s.port)\t\(s.model ?? "?")")
        }

    case "pair":
        guard let query = rest.first, let outPath else { fail(usage) }
        let service = await find(query)
        print("Pairing with \(service.name) (\(service.host):\(service.port))")
        let pairing = AppleTVPairing(service: service, clientName: clientName)
        try await pairing.begin()
        print("Enter PIN: ", terminator: "")
        fflush(stdout)
        guard let pin = readLine(), !pin.isEmpty else {
            await pairing.cancel()
            fail("Cancelled")
        }
        let credentials = try await pairing.finish(pin: pin)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(SavedPairing(service: service, credentials: credentials))
            .write(to: URL(fileURLWithPath: outPath), options: .atomic)
        print("Paired. Credentials saved to \(outPath)")

    default:
        let saved = loadPairing()
        let client = AppleTVClient(service: saved.service, credentials: saved.credentials, clientName: clientName)
        try await client.connect()
        try await runConnected(client)
        await client.disconnect()
    }
}

@MainActor func runConnected(_ client: AppleTVClient) async throws {
    switch command {
    case "press":
        guard let name = rest.first, let button = AppleTVButton(rawValue: name) else { fail(usage) }
        let action: AppleTVPressAction = switch rest.dropFirst().first {
        case "double": .doubleTap
        case "hold": .hold
        default: .tap
        }
        try await client.press(button, action)
        print("ok")

    case "swipe":
        let (from, to): ((Double, Double), (Double, Double)) = switch rest.first {
        case "up": ((500, 800), (500, 200))
        case "down": ((500, 200), (500, 800))
        case "left": ((800, 500), (200, 500))
        case "right": ((200, 500), (800, 500))
        default: fail(usage)
        }
        try await client.swipe(fromX: from.0, fromY: from.1, toX: to.0, toY: to.1)
        print("ok")

    case "text-get":
        print(try await client.currentText().map { "\"\($0)\"" } ?? "(no text field focused)")
    case "text-set":
        try await client.setText(rest.joined(separator: " "))
        print("ok")
    case "text-append":
        try await client.appendText(rest.joined(separator: " "))
        print("ok")
    case "text-clear":
        try await client.clearText()
        print("ok")

    case "apps":
        for app in try await client.apps() { print("\(app.bundleID)\t\(app.name)") }

    case "launch":
        guard let target = rest.first else { fail(usage) }
        if target.contains(":"), let url = URL(string: target) {
            try await client.launch(url: url)
        } else {
            try await client.launch(bundleID: target)
        }
        print("ok")

    case "power":
        switch rest.first {
        case "on": try await client.powerOn(); print("ok")
        case "off": try await client.powerOff(); print("ok")
        case "status": print(try await client.isPoweredOn() ? "on" : "off")
        default: fail(usage)
        }

    case "watch":
        print("Connected. Watching for events, Ctrl-C to stop.")
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                for await state in client.stateUpdates { print("state: \(state)") }
            }
            group.addTask {
                for await text in client.textFocusUpdates {
                    print(text.map { "text field focused: \"\($0)\"" } ?? "text field unfocused")
                }
            }
            group.addTask {
                for await on in client.powerUpdates { print("power: \(on ? "on" : "off")") }
            }
        }

    default:
        fail(usage)
    }
}

do {
    try await run()
} catch {
    fail("Error: \(describe(error))")
}
