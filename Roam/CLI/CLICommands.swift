#if os(macOS)
import Foundation

enum CLIKeys {
    static let table: [(names: [String], key: String, help: String)] = [
        (["home"], "Home", "Home screen"),
        (["back"], "Back", "Back"),
        (["up"], "Up", "D-pad up"),
        (["down"], "Down", "D-pad down"),
        (["left"], "Left", "D-pad left"),
        (["right"], "Right", "D-pad right"),
        (["select", "ok"], "Select", "OK / select"),
        (["play", "pause", "playpause"], "Play", "Play / pause"),
        (["rev", "rewind", "rw"], "Rev", "Rewind"),
        (["fwd", "forward", "ff", "fastforward"], "Fwd", "Fast forward"),
        (["replay", "instantreplay"], "InstantReplay", "Instant replay"),
        (["info", "options", "star"], "Info", "Options (*)"),
        (["backspace", "delete"], "Backspace", "Delete a character on the on-screen keyboard"),
        (["enter"], "Enter", "Submit the on-screen keyboard"),
        (["search"], "Search", "Search key"),
        (["volumeup", "volup", "vol+"], "VolumeUp", "Volume up one step"),
        (["volumedown", "voldown", "vol-"], "VolumeDown", "Volume down one step"),
        (["volumemute", "mutetoggle"], "VolumeMute", "Toggle mute"),
        (["power"], "Power", "Toggle power"),
        (["poweron"], "PowerOn", "Power on (TVs)"),
        (["poweroff"], "PowerOff", "Power off (TVs)"),
        (["channelup", "chup"], "ChannelUp", "Channel up (TV tuner)"),
        (["channeldown", "chdown"], "ChannelDown", "Channel down (TV tuner)"),
        (["inputtuner", "tuner"], "InputTuner", "Switch to the antenna tuner"),
        (["hdmi1", "inputhdmi1"], "InputHDMI1", "Switch to HDMI 1"),
        (["hdmi2", "inputhdmi2"], "InputHDMI2", "Switch to HDMI 2"),
        (["hdmi3", "inputhdmi3"], "InputHDMI3", "Switch to HDMI 3"),
        (["hdmi4", "inputhdmi4"], "InputHDMI4", "Switch to HDMI 4"),
        (["av1", "inputav1"], "InputAV1", "Switch to AV"),
        (["findremote"], "FindRemote", "Make the physical remote beep"),
    ]

    /// An alias, an ECP key name in any case, or a literal like `Lit_a`.
    static func resolve(_ raw: String) -> String? {
        let lowered = raw.lowercased()
        if let entry = table.first(where: { $0.names.contains(lowered) || $0.key.lowercased() == lowered }) {
            return entry.key
        }
        if lowered.hasPrefix("lit_"), raw.count > 4 {
            return "Lit_" + raw.dropFirst(4)
        }
        return nil
    }

    /// `down`, `down:3` or `down*3`.
    static func parse(_ raw: String) throws -> (key: String, count: Int) {
        var name = raw
        var count = 1
        if let separator = raw.lastIndex(where: { $0 == "*" || $0 == ":" }),
           let parsed = Int(raw[raw.index(after: separator)...]), resolve(String(raw[..<separator])) != nil
        {
            name = String(raw[..<separator])
            count = parsed
        }
        guard let key = resolve(name) else {
            throw CLIError.usage("Unknown key '\(raw)'. Run `roam keys` for the list.")
        }
        guard (1...200).contains(count) else { throw CLIError.usage("Repeat count must be 1 to 200") }
        return (key, count)
    }

    static func listing() -> CLIResult {
        let width = table.map { $0.names.joined(separator: ", ").count }.max() ?? 0
        let lines = table.map { entry in
            let names = entry.names.joined(separator: ", ")
            return names.padding(toLength: width + 2, withPad: " ", startingAt: 0) + entry.help
        }
        let json: JSONValue = .array(table.map {
            ["key": .string($0.key), "aliases": .array($0.names.map { .string($0) }), "help": .string($0.help)]
        })
        return .done(lines.joined(separator: "\n") + "\n\nAny ECP key name (case-insensitive) and Lit_<char> also work.", ["keys": json])
    }
}

@MainActor
struct CLICommands {
    let remote: CLIRemote
    let options: CLIOptions

    var name: String { remote.target.name }

    // MARK: Keys and text

    func press(_ args: [String]) async throws -> CLIResult {
        var delay = 0.1
        var keys: [String] = []
        var index = 0
        while index < args.count {
            if args[index] == "--delay" {
                guard index + 1 < args.count else { throw CLIError.usage("--delay needs a value") }
                delay = try CLIRunner.duration(args[index + 1])
                index += 2
                continue
            }
            let (key, count) = try CLIKeys.parse(args[index])
            keys += Array(repeating: key, count: count)
            index += 1
        }
        guard !keys.isEmpty else { throw CLIError.usage("press <key>... (see `roam keys`)") }
        for (offset, key) in keys.enumerated() {
            if offset > 0 && delay > 0 { try await Task.sleep(for: .seconds(delay)) }
            try await remote.pressKey(key)
        }
        return .done("", ["pressed": .array(keys.map { .string($0) }), "transport": .string(remote.transport)])
    }

    func type(_ args: inout [String]) async throws -> CLIResult {
        let forceKeys = args.contains("--keys")
        let enter = args.contains("--enter")
        args.removeAll { $0 == "--keys" || $0 == "--enter" }
        let text = args.joined(separator: " ")
        guard !text.isEmpty else { throw CLIError.usage("type <text> [--enter] [--keys]") }

        var method = "keys"
        var confirmed: Bool?
        if !forceKeys, let session = await remote.session(), let field = try? await session.queryTexteditState(), let id = field.id {
            confirmed = try await setText((field.text ?? "") + text, id: id, session: session)
            method = "textedit"
        } else {
            for character in text {
                try await remote.pressKey(getKeypressForKey(key: character))
            }
        }
        if enter {
            try await remote.pressKey("Enter")
        }
        return .done("", ["typed": .string(text), "method": .string(method), "confirmed": .opt(confirmed), "enter": .bool(enter)])
    }

    func text(_ args: [String]) async throws -> CLIResult {
        let action = args.first?.lowercased() ?? "get"
        let value = args.dropFirst().joined(separator: " ")
        let session = try await remote.requireSession(for: "Text editing")
        let field = try await session.queryTexteditState()
        switch action {
        case "get", "show":
            guard let id = field.id else {
                return .done("No text field is open", ["open": false, "id": nil, "text": nil])
            }
            return .done(field.text ?? "", ["open": true, "id": .string(id), "text": .opt(field.text)])
        case "set", "replace", "clear", "append":
            guard let id = field.id else {
                throw CLIError(message: "No text field is open on \(name). Open a keyboard first, or use `roam search`.")
            }
            let newText = switch action {
            case "clear": ""
            case "append": (field.text ?? "") + value
            default: value
            }
            let confirmed = try await setText(newText, id: id, session: session)
            return .done("", ["id": .string(id), "text": .string(newText), "confirmed": .bool(confirmed)])
        default:
            throw CLIError.usage("text [get|set <text>|append <text>|clear]")
        }
    }

    /// The TV applies the text a moment after acknowledging it, so wait until a read returns it
    /// and the next command sees the field as written.
    private func setText(_ text: String, id: String, session: ECPWebsocketClient) async throws -> Bool {
        try await session.setTextEdit(text, texteditId: id)
        let deadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < deadline {
            if (try? await session.queryTexteditState().text) == text { return true }
            try await Task.sleep(for: .milliseconds(100))
        }
        return false
    }

    func search(_ args: [String]) async throws -> CLIResult {
        let query = args.joined(separator: " ")
        guard !query.isEmpty else { throw CLIError.usage("search <query>") }
        let session = try await remote.requireSession(for: "Search")
        try await session.openSearch()
        let deadline = ContinuousClock.now + .seconds(8)
        while ContinuousClock.now < deadline {
            if let id = try? await session.queryTexteditState().id {
                let confirmed = try await setText(query, id: id, session: session)
                return .done("", ["query": .string(query), "textedit_id": .string(id), "confirmed": .bool(confirmed)])
            }
            try await Task.sleep(for: .milliseconds(250))
        }
        throw CLIError(message: "Search opened on \(name), but no text field appeared to type into")
    }

    // MARK: Apps

    func installedApps() async throws -> [(id: String, name: String, type: String?, version: String?)] {
        let root = try await remote.request("query-apps").xml()
        let apps = (try? root.nodes(forXPath: "app")) ?? []
        return apps.compactMap { node in
            guard let element = node as? XMLElement, let id = element.attribute(forName: "id")?.stringValue else { return nil }
            return (id, element.stringValue ?? id, element.attribute(forName: "type")?.stringValue, element.attribute(forName: "version")?.stringValue)
        }
    }

    /// A numeric id is taken as is; anything else must name one installed app.
    func resolveApp(_ query: String) async throws -> (id: String, name: String) {
        let apps = try await installedApps()
        if query.allSatisfy(\.isNumber) { return (query, apps.first { $0.id == query }?.name ?? query) }
        let lowered = query.lowercased()
        let match = apps.first { $0.id == query || $0.name.lowercased() == lowered }
            ?? {
                let partial = apps.filter { $0.name.lowercased().contains(lowered) }
                return partial.count == 1 ? partial[0] : nil
            }()
        guard let match else {
            let close = apps.filter { $0.name.lowercased().contains(lowered) }.map(\.name)
            let hint = close.isEmpty ? "Run `roam apps` for the list." : "Did you mean: \(close.joined(separator: ", "))?"
            throw CLIError(message: "No single app matches '\(query)'. \(hint)")
        }
        return (match.id, match.name)
    }

    func apps() async throws -> CLIResult {
        let apps = try await installedApps()
        let width = apps.map(\.id.count).max() ?? 0
        let text = apps.map { $0.id.padding(toLength: width + 2, withPad: " ", startingAt: 0) + $0.name }.joined(separator: "\n")
        let json: JSONValue = .array(apps.map {
            ["id": .string($0.id), "name": .string($0.name), "type": .opt($0.type), "version": .opt($0.version)]
        })
        return .done(text, ["apps": json])
    }

    func launch(_ args: [String]) async throws -> CLIResult {
        var params: [String: String] = [:]
        var words: [String] = []
        var wait = false
        for arg in args {
            if arg == "--wait" {
                wait = true
            } else if let equals = arg.firstIndex(of: "="), !arg.hasPrefix("=") {
                params[String(arg[..<equals])] = String(arg[arg.index(after: equals)...])
            } else {
                words.append(arg)
            }
        }
        let query = words.joined(separator: " ")
        guard !query.isEmpty else { throw CLIError.usage("launch <app name or id> [contentId=... mediaType=...] [--wait]") }

        let (appId, appName) = try await resolveApp(query)
        try await remote.launch(appId, params: params)
        if wait {
            let deadline = ContinuousClock.now + .seconds(15)
            while ContinuousClock.now < deadline {
                if try await activeAppId() == appId { break }
                try await Task.sleep(for: .milliseconds(500))
            }
        }
        return .done("Launched \(appName) (\(appId))", ["id": .string(appId), "name": .string(appName), "params": .object(params.sorted { $0.key < $1.key }.map { ($0.key, .string($0.value)) })])
    }

    private func activeAppId() async throws -> String? {
        let root = try await remote.request("query-active-app").xml()
        return (try? root.nodes(forXPath: "app").first as? XMLElement)?.attribute(forName: "id")?.stringValue
    }

    func activeApp() async throws -> CLIResult {
        let root = try await remote.request("query-active-app").xml()
        let app = try? root.nodes(forXPath: "app").first as? XMLElement
        let saver = try? root.nodes(forXPath: "screensaver").first as? XMLElement
        let appName = app?.stringValue ?? "Home"
        let appId = app?.attribute(forName: "id")?.stringValue
        let saverName = saver?.stringValue
        var text = appId.map { "\(appName) (\($0))" } ?? appName
        if let saverName { text += ", screensaver: \(saverName)" }
        return .done(text, [
            "id": .opt(appId), "name": .string(appName), "type": .opt(app?.attribute(forName: "type")?.stringValue),
            "screensaver": .opt(saverName),
        ])
    }

    func player() async throws -> CLIResult {
        let root = try await remote.request("query-media-player").xml()
        let state = root.attribute(forName: "state")?.stringValue ?? "unknown"
        let plugin = (try? root.nodes(forXPath: "plugin").first as? XMLElement)?.attribute(forName: "name")?.stringValue
        let position = Self.milliseconds(ECPXML.text(root, "position"))
        let duration = Self.milliseconds(ECPXML.text(root, "duration"))
        var text = state
        if let plugin { text += " in \(plugin)" }
        if let position { text += " at \(Self.clock(position))" }
        if let duration { text += " of \(Self.clock(duration))" }
        return .done(text, [
            "state": .string(state), "app": .opt(plugin), "position_ms": .opt(position), "duration_ms": .opt(duration),
            "is_live": .opt(ECPXML.text(root, "is_live").map { $0 == "true" }), "raw": ECPXML.json(root),
        ])
    }

    private static func milliseconds(_ raw: String?) -> Int? {
        raw.flatMap { Int($0.replacingOccurrences(of: " ms", with: "")) }
    }

    private static func clock(_ ms: Int) -> String {
        let seconds = ms / 1000
        return seconds >= 3600
            ? String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
            : String(format: "%d:%02d", seconds / 60, seconds % 60)
    }

    // MARK: Volume

    private func audioState() async throws -> (volume: Int?, muted: Bool?) {
        let root = try await remote.request("query-audio-device").xml()
        return (ECPXML.text(root, "global/volume").flatMap { Int($0) }, ECPXML.text(root, "global/muted").map { $0 == "true" })
    }

    private func isTV() async -> Bool? {
        guard let root = try? await remote.request("query-device-info").xml() else { return nil }
        return ECPXML.text(root, "is-tv").map { $0 == "true" }
    }

    private func volumeResult(_ verb: String) async throws -> CLIResult {
        guard await isTV() != false else {
            return .done("\(name) passes volume to the TV over HDMI-CEC and cannot report a level", [
                "volume": nil, "muted": nil, "action": .string(verb), "note": "not a Roku TV",
            ])
        }
        let state = try await audioState()
        let level = state.volume.map(String.init) ?? "unknown"
        let text = "volume \(level)\(state.muted == true ? " (muted)" : "")"
        return .done(text, ["volume": .opt(state.volume), "muted": .opt(state.muted), "action": .string(verb)])
    }

    private func step(_ key: String, _ count: Int) async throws {
        for index in 0..<count {
            if index > 0 { try await Task.sleep(for: .milliseconds(45)) }
            try await remote.pressKey(key)
        }
    }

    func volume(_ args: [String]) async throws -> CLIResult {
        let verb = args.first?.lowercased() ?? "get"
        let amount = args.dropFirst().first
        switch verb {
        case "get", "show", "status":
            return try await volumeResult("get")
        case "up", "+", "down", "-":
            let count = try amount.map { raw -> Int in
                guard let value = Int(raw), (1...100).contains(value) else { throw CLIError.usage("volume \(verb) takes a step count from 1 to 100") }
                return value
            } ?? 1
            try await step(verb == "up" || verb == "+" ? "VolumeUp" : "VolumeDown", count)
            if await isTV() == true {
                try await Task.sleep(for: .milliseconds(250))
                return try await volumeResult(verb)
            }
            return .done("", ["action": .string(verb), "steps": .int(count)])
        case "set":
            guard let raw = amount, let target = Int(raw), (0...100).contains(target) else {
                throw CLIError.usage("volume set <0-100>")
            }
            return try await setVolume(target)
        case "mute", "unmute":
            let want = verb == "mute"
            if let muted = try? await audioState().muted {
                if muted != want { try await remote.pressKey("VolumeMute") }
                try await Task.sleep(for: .milliseconds(250))
                return try await volumeResult(verb)
            }
            try await remote.pressKey("VolumeMute")
            return .done("Toggled mute (\(name) does not report its mute state)", ["action": "toggle-mute"])
        case "toggle":
            try await remote.pressKey("VolumeMute")
            return .done("", ["action": "toggle-mute"])
        default:
            if let target = Int(verb), (0...100).contains(target) {
                return try await setVolume(target)
            }
            throw CLIError.usage("volume [get|up [n]|down [n]|set <0-100>|mute|unmute|toggle]")
        }
    }

    /// Roku has no absolute volume request, so this steps from the level the TV reports and
    /// re-reads until it lands, since a TV can drop presses that arrive while its overlay animates.
    private func setVolume(_ target: Int) async throws -> CLIResult {
        guard await isTV() != false else {
            throw CLIError(message: "\(name) is not a Roku TV, so it cannot report a volume level to aim at. Use `volume up <n>` or `volume down <n>`.")
        }
        var attempts = 0
        while attempts < 4 {
            guard let current = try await audioState().volume else {
                throw CLIError(message: "\(name) did not report its volume")
            }
            let difference = target - current
            if difference == 0 { break }
            try await step(difference > 0 ? "VolumeUp" : "VolumeDown", abs(difference))
            try await Task.sleep(for: .milliseconds(350))
            attempts += 1
        }
        let result = try await volumeResult("set")
        if case .object(let pairs) = result.json, let volume = pairs.first(where: { $0.0 == "volume" })?.1, case .int(let level) = volume, level != target {
            throw CLIError(message: "Volume settled at \(level) instead of \(target)")
        }
        return result
    }

    // MARK: Power and inputs

    private func powerMode() async -> String? {
        guard let root = try? await remote.request("query-device-info", timeout: 2).xml() else { return nil }
        return ECPXML.text(root, "power-mode")
    }

    func power(_ args: [String]) async throws -> CLIResult {
        let verb = args.first?.lowercased() ?? "status"
        switch verb {
        case "status", "get", "state":
            let mode = await powerMode()
            return .done(mode ?? "unreachable", ["power_mode": .opt(mode), "on": .opt(mode.map { $0 == "PowerOn" })])
        case "on":
            if await powerMode() == "PowerOn" {
                return .done("Already on", ["power_mode": "PowerOn", "changed": false])
            }
            if !remote.target.macs.isEmpty {
                await sendWolToDevice(macs: remote.target.macs)
            }
            try await remote.pressKey("PowerOn")
            try await Task.sleep(for: .milliseconds(800))
            let mode = await powerMode()
            return .done(mode ?? "sent", ["power_mode": .opt(mode), "changed": true])
        case "off":
            try await remote.pressKey("PowerOff")
            return .done("", ["sent": "PowerOff"])
        case "toggle":
            try await remote.pressKey("Power")
            return .done("", ["sent": "Power"])
        default:
            throw CLIError.usage("power [status|on|off|toggle]")
        }
    }

    func wake() async throws -> CLIResult {
        let macs = remote.target.macs
        guard !macs.isEmpty else {
            throw CLIError(message: "No MAC address is saved for \(name). Add the device with `roam add` while it is on.")
        }
        await sendWolToDevice(macs: macs)
        return .done("Sent Wake-on-LAN to \(macs.joined(separator: ", "))", ["macs": .array(macs.map { .string($0) })])
    }

    func input(_ args: [String]) async throws -> CLIResult {
        guard let raw = args.first?.lowercased() else { throw CLIError.usage("input <hdmi1|hdmi2|hdmi3|hdmi4|av1|tuner>") }
        let key = switch raw {
        case "1", "2", "3", "4": "InputHDMI\(raw)"
        case "tuner", "antenna", "tv", "live": "InputTuner"
        case "av", "av1": "InputAV1"
        default: CLIKeys.resolve(raw).flatMap { $0.hasPrefix("Input") ? $0 : nil } ?? ""
        }
        guard !key.isEmpty else { throw CLIError.usage("input <hdmi1|hdmi2|hdmi3|hdmi4|av1|tuner>") }
        try await remote.pressKey(key)
        return .done("", ["sent": .string(key)])
    }

    // MARK: Info

    func info() async throws -> CLIResult {
        let root = try await remote.request("query-device-info").xml()
        let fields = ["user-device-name", "friendly-model-name", "model-number", "software-version", "power-mode", "network-type", "is-tv"]
        let text = fields.compactMap { field in ECPXML.text(root, field).map { "\(field): \($0)" } }.joined(separator: "\n")
        return .done(text, ECPXML.json(root))
    }

    func status() async throws -> CLIResult {
        var pairs: [(String, JSONValue)] = [
            ("device", .string(name)), ("host", .string(remote.target.host)),
        ]
        var lines = ["device: \(name) (\(remote.target.host))"]

        let infoRoot = try? await remote.request("query-device-info", timeout: 3).xml()
        guard let infoRoot else {
            throw CLIError.device("\(name) is not answering at \(remote.target.host)")
        }
        let mode = ECPXML.text(infoRoot, "power-mode")
        let tv = ECPXML.text(infoRoot, "is-tv").map { $0 == "true" }
        pairs += [("power_mode", .opt(mode)), ("is_tv", .opt(tv)), ("transport", .string(remote.transport))]
        lines.append("power: \(mode ?? "unknown")")

        if let app = try? await activeApp() {
            pairs.append(("active_app", app.json))
            lines.append("app: \(app.text)")
        }
        if let player = try? await player() {
            pairs.append(("player", player.json))
            lines.append("player: \(player.text)")
        }
        if tv == true, let audio = try? await audioState() {
            pairs.append(("volume", .opt(audio.volume)))
            pairs.append(("muted", .opt(audio.muted)))
            lines.append("volume: \(audio.volume.map(String.init) ?? "unknown")\(audio.muted == true ? " (muted)" : "")")
        }
        if let session = await remote.session(), let field = try? await session.queryTexteditState() {
            pairs.append(("textedit", ["open": .bool(field.id != nil), "id": .opt(field.id), "text": .opt(field.text)]))
            lines.append("text field: \(field.id == nil ? "closed" : "open \"\(field.text ?? "")\"")")
        }
        return .done(lines.joined(separator: "\n"), .object(pairs))
    }

    func raw(_ args: [String]) async throws -> CLIResult {
        guard let request = args.first else { throw CLIError.usage("ecp <request> [name=value ...], e.g. ecp query-media-player") }
        var params: [String: String] = [:]
        for arg in args.dropFirst() {
            guard let equals = arg.firstIndex(of: "=") else { throw CLIError.usage("ECP parameters are name=value, got '\(arg)'") }
            var key = String(arg[..<equals])
            if key.hasPrefix("param-") { key = String(key.dropFirst("param-".count)) }
            params[key] = String(arg[arg.index(after: equals)...])
        }
        let reply = try await remote.request(request, params)
        var json: [(String, JSONValue)] = [("request", .string(request)), ("content_type", .opt(reply.contentType))]
        if let root = try? reply.xml() {
            json.append(("body", ECPXML.json(root)))
        } else {
            json.append(("body", .string(reply.text)))
        }
        return .done(reply.text, .object(json))
    }
}

enum CLIHelp {
    static let text = """
    roam: control a Roku from the command line. Ships inside Roam.app.

    USAGE
      roam [options] <command> [args]
      roam [options] batch ["cmd; cmd; ..."]   (or a script on stdin: roam batch < FILE)

    OPTIONS (before the command)
      -d, --device <name|id|ip>  Target device (default: Roam's selected device, or $ROAM_DEVICE)
      -j, --json                 One JSON object per command on stdout: {"command","ok","result"|"error"}
      --timeout <dur>            Connect and request timeout (default 5s)
      --http                     Skip the ECP session and use plain HTTP ECP
      -k, --keep-going           In a batch, continue after a failed command
      -v, --verbose              Log connection details to stderr

    DEVICES
      devices [--all]            Saved devices; * marks the default
      scan                       Search the network and save what is found
      add <ip|host>              Save a device by address
      use <device>               Make a saved device the default (also in the app)

    REMOTE
      press <key>... [--delay 100ms]
                                 Press keys in order. Repeat with down:3. `roam keys` lists names.
      <key>                      Shorthand for press, e.g. `roam home`, `roam select`
      type <text> [--enter] [--keys]
                                 Type into the open text field. Uses ECP textedit when a field is
                                 open (one request), otherwise per-character keypresses.
      text [get|set <t>|append <t>|clear]
                                 Read or replace the open text field directly
      search <query>             Open Roku search and fill in the query
      launch <app|id> [contentId=.. mediaType=..] [--wait]
                                 Launch a channel by name or id, with optional deep link params
      open <url>                 Open a streaming link (YouTube, Netflix, Hulu, Disney+, ...) in
                                 its channel, the same links Roam offers to open when copied
      icon <app> [--raw] > icon.png
                                 Write a channel's icon to stdout as PNG (--raw: as the device sent it)
      apps                       Installed channels
      active                     The app in the foreground
      player                     Media player state, position and duration
      volume [get|up [n]|down [n]|set <0-100>|mute|unmute|toggle]
                                 `set` needs a Roku TV: it steps to the level and verifies it
      power [status|on|off|toggle]
      wake                       Send Wake-on-LAN to the saved MAC addresses
      input <hdmi1-4|av1|tuner>
      info                       Full device-info
      status                     Power, app, player, volume and text field in one call
      watch [--events a,b] [--until event] [--for 30s] [--count n]
                                 Print TV events as they happen (one JSON object per line with
                                 --json): text field, power, volume, playback. --until exits when
                                 that event arrives, and fails if --for runs out first.
      headphones [--for 30s]     Private listening through the Mac's speakers until Ctrl-C.
                                 The TV mutes its own speakers meanwhile.
      headphones --out wav|s16le|f32le [--play] [--for 30s] > file
                                 Stream TV audio to stdout (48 kHz stereo), optionally also playing it
      voice-route [device|ip] [--service Wi-Fi] [--clear]
                                 Print the Wi-Fi route command for Roku TV built-in voice search.
                                 Pipe to `sudo sh` to apply: `roam voice-route | sudo sh`
      install-cli [--system | --dir <path> | --uninstall]
                                 Print the shell commands to link or remove `roam` on PATH.
                                 Pipe to `sh` (or `sudo sh` with `--system`) to run.
      ecp <request> [name=value ...]
                                 Send any ECP request, e.g. `ecp query-tv-active-channel`
      wait <dur>                 Pause, e.g. `wait 2s` (useful in batches)

    BATCHES
      Commands are separated by newlines or `;`, quotes work as in a shell, # starts a comment.
      One connection is reused for the whole batch, and a failure stops it unless -k is given.
      A line can start with its own -d to address another device.

        roam batch "home; wait 2s; launch YouTube --wait; search lofi beats"
        printf 'power on\\nwait 3s\\nvolume set 15\\ninput hdmi2\\n' | roam --json batch

    FILES
      Roam is sandboxed, so the CLI cannot open paths itself. Use redirection, which works:
      roam batch < script.txt, roam icon Netflix > netflix.png, roam headphones --out wav > tv.wav

    EXIT STATUS
      0 success, 1 a command failed, 2 usage error, 3 device not found or unreachable

    INSTALL
      /Applications/Roam.app/Contents/MacOS/Roam install-cli | sh
      /Applications/Roam.app/Contents/MacOS/Roam install-cli --system | sudo sh
    """
}
#endif
