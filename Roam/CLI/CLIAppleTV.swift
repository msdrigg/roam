#if os(macOS)
import Foundation
import RoamAppleTV

/// The CLI commands an Apple TV supports, over the Companion session the app
/// uses. ECP-only commands fail with a message saying so.
@MainActor
struct CLIAppleTV {
    let device: Device
    let options: CLIOptions

    var name: String { device.name }

    func execute(_ verb: String, _ args: [String]) async throws -> CLIResult {
        switch verb {
        case "press", "key", "keys-press":
            return try await press(args)
        case "type":
            return try await type(args)
        case "text", "textedit":
            return try await text(args)
        case "launch":
            return try await launch(args.joined(separator: " "))
        case "open":
            guard let raw = args.first, let target = appleTVLaunchTarget(raw) else {
                throw CLIError.usage("open <url>")
            }
            try await run { try await $0.openLaunchTarget(target) }
            let opened = target.url?.absoluteString ?? target.bundleID ?? raw
            return .done("Opened \(opened)", ["url": .string(opened)])
        case "apps", "channels":
            return try await apps()
        case "volume", "vol":
            return try await volume(args)
        case "mute", "unmute":
            try await run { try await $0.press(.mute) }
            return .done("Toggled mute", ["action": .string(verb), "note": "Apple TV does not report mute state"])
        case "power":
            return try await power(args.first?.lowercased() ?? "toggle")
        case "wake", "wol":
            return try await power("on")
        case "info", "device-info", "status", "state":
            return info()
        default:
            if CLIKeys.resolve(verb) != nil {
                return try await press([verb] + args)
            }
            throw CLIError.device("`\(verb)` works only with Roku devices, and \(name) is an Apple TV")
        }
    }

    private func run<T>(_ body: @MainActor (AppleTVSession) async throws -> T) async throws -> T {
        do {
            return try await AppleTVRemote.perform(on: device, timeout: options.connectTimeout, body)
        } catch let error as AppleTVSessionError {
            throw CLIError.device("\(name): \(error.localizedDescription)")
        } catch let error as CLIError {
            throw error
        } catch {
            throw CLIError(message: "\(name): \(error)")
        }
    }

    private func press(_ args: [String]) async throws -> CLIResult {
        var buttons: [RemoteButton] = []
        var literal = ""
        for arg in args {
            let (key, count) = try CLIKeys.parse(arg)
            if key.hasPrefix("Lit_") {
                literal += String(repeating: String(key.dropFirst(4)), count: count)
                continue
            }
            guard let button = RemoteButton(rawValue: key), button == .power || button.appleTVKeyPress != nil else {
                throw CLIError.usage("\(arg) has no Apple TV equivalent")
            }
            buttons += Array(repeating: button, count: count)
        }
        guard !buttons.isEmpty || !literal.isEmpty else { throw CLIError.usage("press <key>... (see `roam keys`)") }
        try await run { session in
            for button in buttons {
                try await session.press(button)
                try await Task.sleep(for: .milliseconds(100))
            }
            for character in literal {
                try await session.pressCharacter(character)
            }
        }
        return .done("", ["pressed": .array(buttons.map { .string($0.rawValue) }), "transport": "companion"])
    }

    private func type(_ args: [String]) async throws -> CLIResult {
        let enter = args.contains("--enter")
        let text = args.filter { $0 != "--enter" && $0 != "--keys" }.joined(separator: " ")
        guard !text.isEmpty else { throw CLIError.usage("type <text> [--enter]") }
        try await run { session in
            guard let current = session.focusedText else {
                throw CLIError(message: "No text field is open on \(name)")
            }
            try await session.setText(current + text)
            if enter {
                try await session.press(.select)
            }
        }
        return .done("", ["typed": .string(text), "method": "textedit", "enter": .bool(enter)])
    }

    private func text(_ args: [String]) async throws -> CLIResult {
        let action = args.first?.lowercased() ?? "get"
        let value = args.dropFirst().joined(separator: " ")
        return try await run { session in
            guard let current = session.focusedText else {
                if action == "get" || action == "show" {
                    return .done("No text field is open", ["open": false, "text": nil])
                }
                throw CLIError(message: "No text field is open on \(name)")
            }
            switch action {
            case "get", "show":
                return .done(current, ["open": true, "text": .string(current)])
            case "set", "replace", "clear", "append":
                let newText = switch action {
                case "clear": ""
                case "append": current + value
                default: value
                }
                try await session.setText(newText)
                return .done("", ["text": .string(newText)])
            default:
                throw CLIError.usage("text [get|set <text>|append <text>|clear]")
            }
        }
    }

    private func launch(_ query: String) async throws -> CLIResult {
        guard !query.isEmpty else { throw CLIError.usage("launch <app name or bundle id>") }
        let lowered = query.lowercased()
        let app: AppleTVApp = try await run { session in
            let apps = try await session.apps()
            let match = apps.first { $0.bundleID == query || $0.name.lowercased() == lowered }
                ?? {
                    let partial = apps.filter { $0.name.lowercased().contains(lowered) }
                    return partial.count == 1 ? partial[0] : nil
                }()
            guard let match else {
                throw CLIError(message: "No single app matches '\(query)'. Run `roam apps` for the list.")
            }
            try await session.launchApp(match.bundleID)
            return match
        }
        return .done("Launched \(app.name) (\(app.bundleID))", ["id": .string(app.bundleID), "name": .string(app.name)])
    }

    private func apps() async throws -> CLIResult {
        let apps = try await run { try await $0.apps() }
        let width = apps.map(\.bundleID.count).max() ?? 0
        let text = apps.map { $0.bundleID.padding(toLength: width + 2, withPad: " ", startingAt: 0) + $0.name }
            .joined(separator: "\n")
        return .done(text, ["apps": .array(apps.map { ["id": .string($0.bundleID), "name": .string($0.name)] })])
    }

    private func volume(_ args: [String]) async throws -> CLIResult {
        let verb = args.first?.lowercased() ?? "get"
        let count = Int(args.dropFirst().first ?? "1") ?? 1
        let button: RemoteButton
        switch verb {
        case "up", "+": button = .volumeUp
        case "down", "-": button = .volumeDown
        case "mute", "unmute": button = .mute
        default:
            throw CLIError.usage("Apple TV supports volume up|down [count] and volume mute, but cannot report a level")
        }
        guard (1...100).contains(count) else { throw CLIError.usage("volume \(verb) takes a step count from 1 to 100") }
        try await run { session in
            for _ in 0..<(button == .mute ? 1 : count) {
                try await session.press(button)
            }
        }
        return .done("", ["action": .string(verb), "volume": nil])
    }

    private func power(_ verb: String) async throws -> CLIResult {
        let button: RemoteButton
        switch verb {
        case "on": button = .powerOn
        case "off": button = .powerOff
        case "toggle": button = .power
        default: throw CLIError.usage("power [on|off|toggle]")
        }
        try await run { try await $0.press(button) }
        return .done("", ["action": .string(verb)])
    }

    private func info() -> CLIResult {
        let host = device.companionEndpoint?.host ?? device.location
        let model = device.friendlyModelName ?? device.modelName ?? "Apple TV"
        return .done("\(name)  \(host)  \(model)", [
            "name": .string(name), "id": .string(device.udn), "host": .string(host), "model": .string(model),
            "kind": "apple-tv",
        ])
    }
}
#endif
