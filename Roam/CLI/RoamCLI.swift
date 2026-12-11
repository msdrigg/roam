#if os(macOS)
import Foundation

struct CLIOptions {
    var device: String?
    var json = false
    var verbose = false
    var forceHTTP = false
    var keepGoing = false
    var connectTimeout: Double = 5
    var requestTimeout: Double = 5

    func note(_ message: String) {
        if verbose { CLIStream.err("roam: \(message)") }
    }
}

enum RoamCLI {
    static let executableName = "Roam"

    /// The app runs as the CLI when started through a link with another name (`roam`), or with a
    /// first argument that is not one of the `-Flag` launch arguments Xcode and the tests pass.
    static func shouldHandle(_ arguments: [String]) -> Bool {
        guard let zeroth = arguments.first else { return false }
        if URL(fileURLWithPath: zeroth).lastPathComponent != executableName { return true }
        guard let first = arguments.dropFirst().first else { return false }
        return !first.hasPrefix("-") || ["-h", "--help", "--version", "--json", "-d", "--device"].contains(first)
    }

    @MainActor
    static func start(_ arguments: [String]) -> Never {
        execResolvedPathIfLinked()
        signal(SIGPIPE, SIG_IGN)
        let args = Array(arguments.dropFirst())
        CLIStream.isolateStdout(verbose: args.contains("-v") || args.contains("--verbose"))
        Task { @MainActor in
            let code = await CLIRunner().main(args)
            exit(code)
        }
        dispatchMain()
    }

    /// Started through a symlink such as /usr/local/bin/roam, the process takes the link as its
    /// executable path and `Bundle.main` misses Roam.app. Exec the real path, keeping argv[0].
    private static func execResolvedPathIfLinked() {
        var size: UInt32 = 0
        _NSGetExecutablePath(nil, &size)
        var buffer = [CChar](repeating: 0, count: Int(size))
        guard _NSGetExecutablePath(&buffer, &size) == 0, let resolved = realpath(buffer, nil) else { return }
        defer { free(resolved) }
        let current = FileManager.default.string(withFileSystemRepresentation: buffer, length: strlen(buffer))
        let real = FileManager.default.string(withFileSystemRepresentation: resolved, length: strlen(resolved))
        if real != current, URL(fileURLWithPath: real).lastPathComponent == executableName {
            execv(resolved, CommandLine.unsafeArgv)
        }
    }
}

@MainActor
final class CLIRunner {
    private var remotes: [String: CLIRemote] = [:]
    private var devicesLoaded = false
    private var savedDevices: [Device] = []
    private var primaryId: String?

    func main(_ args: [String]) async -> Int32 {
        let code: Int32
        do {
            var options = CLIOptions()
            if let env = ProcessInfo.processInfo.environment["ROAM_DEVICE"], !env.isEmpty {
                options.device = env
            }
            let words = try Self.parseOptions(args, into: &options)
            code = await run(words, options: options)
        } catch let error as CLIError {
            CLIStream.err("roam: \(error.message)")
            code = error.exitCode
        } catch {
            CLIStream.err("roam: \(error)")
            code = 1
        }
        for remote in remotes.values {
            await remote.close()
        }
        return code
    }

    private func run(_ words: [String], options: CLIOptions) async -> Int32 {
        guard let verb = words.first else {
            CLIStream.out(CLIHelp.text)
            return 0
        }
        if verb == "batch" || verb == "run" {
            return await runBatch(Array(words.dropFirst()), options: options)
        }
        return await runOne(words, options: options, label: Self.label(words))
    }

    // MARK: - Batches

    private func runBatch(_ words: [String], options: CLIOptions) async -> Int32 {
        var script = ""
        do {
            if words.isEmpty || words == ["-"] {
                script = String(bytes: FileHandle.standardInput.readDataToEndOfFile(), encoding: .utf8) ?? ""
            } else if words.first == "-f" || words.first == "--file" {
                guard words.count == 2 else { throw CLIError.usage("batch -f takes one file") }
                guard let text = try? String(contentsOfFile: words[1], encoding: .utf8) else {
                    throw CLIError.usage("Roam's sandbox cannot open \(words[1]) by path. Redirect it instead: roam batch < \(words[1])")
                }
                script = text
            } else {
                script = words.joined(separator: "; ")
            }
        } catch let error as CLIError {
            CLIStream.err("roam: \(error.message)")
            return error.exitCode
        } catch {
            CLIStream.err("roam: \(error.localizedDescription)")
            return 1
        }

        let lines: [[String]]
        do {
            lines = try CLITokenizer.statements(script)
        } catch let error as CLIError {
            CLIStream.err("roam: \(error.message)")
            return error.exitCode
        } catch {
            return 1
        }

        var worst: Int32 = 0
        for line in lines {
            var lineOptions = options
            let words: [String]
            do {
                words = try Self.parseOptions(line, into: &lineOptions)
            } catch let error as CLIError {
                report(label: line.joined(separator: " "), error: error, options: options)
                worst = max(worst, error.exitCode)
                if !options.keepGoing { return worst }
                continue
            } catch {
                return 1
            }
            guard !words.isEmpty else { continue }
            let code = await runOne(words, options: lineOptions, label: Self.label(line))
            worst = max(worst, code)
            if code != 0 && !options.keepGoing { return code }
        }
        return worst
    }

    // MARK: - One command

    private func runOne(_ words: [String], options: CLIOptions, label: String) async -> Int32 {
        do {
            let result = try await execute(words, options: options)
            if result.printed {
                return 0
            } else if options.json {
                CLIStream.out(JSONValue.object([("command", .string(label)), ("ok", true), ("result", result.json)]).rendered())
            } else if !result.text.isEmpty {
                CLIStream.out(result.text)
            }
            return 0
        } catch let error as CLIError {
            report(label: label, error: error, options: options)
            return error.exitCode
        } catch {
            report(label: label, error: CLIError(message: "\(error)"), options: options)
            return 1
        }
    }

    private func report(label: String, error: CLIError, options: CLIOptions) {
        if options.json {
            CLIStream.out(JSONValue.object([("command", .string(label)), ("ok", false), ("error", .string(error.message))]).rendered())
        } else {
            CLIStream.err("roam: \(label): \(error.message)")
        }
    }

    private func execute(_ words: [String], options: CLIOptions) async throws -> CLIResult {
        var args = Array(words.dropFirst())
        let verb = words[0].lowercased()
        switch verb {
        case "help", "-h", "--help":
            return .done(CLIHelp.text, ["help": .string(CLIHelp.text)])
        case "version", "--version":
            let info = Bundle.main.infoDictionary
            let version = "\(info?["CFBundleShortVersionString"] as? String ?? "?") (\(info?["CFBundleVersion"] as? String ?? "?"))"
            return .done("roam \(version)", ["version": .string(version)])
        case "keys":
            return CLIKeys.listing()
        case "wait", "sleep":
            let seconds = try Self.duration(args.first)
            try await Task.sleep(for: .seconds(seconds))
            return .done("", ["waited": .double(seconds)])
        case "devices", "list", "ls":
            return try await listDevices(all: args.contains("--all") || args.contains("-a"))
        case "scan":
            return try await scan()
        case "add":
            guard let host = args.first else { throw CLIError.usage("add <ip-or-host>") }
            return try await add(host)
        case "use", "select-device":
            guard let query = args.first else { throw CLIError.usage("use <device>") }
            return try await use(query)
        case "voice-route", "voice-setup":
            return try await voiceRoute(args, options: options)
        case "install-cli":
            return try installCLI(args, options: options)
        default:
            break
        }

        if let device = try await resolveTarget(options.device).device, device.isAppleTV {
            return try await CLIAppleTV(device: device, options: options).execute(verb, args)
        }
        let remote = try await remote(options)
        let commands = CLICommands(remote: remote, options: options)
        switch verb {
        case "press", "key", "keys-press":
            return try await commands.press(args)
        case "type":
            return try await commands.type(&args)
        case "text", "textedit":
            return try await commands.text(args)
        case "search":
            return try await commands.search(args)
        case "launch":
            return try await commands.launch(args)
        case "open":
            return try await commands.open(args)
        case "icon":
            return try await commands.icon(args)
        case "watch", "events":
            return try await commands.watch(args)
        case "headphones", "listen", "private-listening":
            return try await commands.headphones(args)
        case "apps", "channels":
            return try await commands.apps()
        case "active", "active-app", "app":
            return try await commands.activeApp()
        case "player", "media", "now-playing":
            return try await commands.player()
        case "volume", "vol":
            return try await commands.volume(args)
        case "mute":
            return try await commands.volume(["mute"] + args)
        case "unmute":
            return try await commands.volume(["unmute"] + args)
        case "power":
            return try await commands.power(args)
        case "wake", "wol":
            return try await commands.wake()
        case "input":
            return try await commands.input(args)
        case "info", "device-info":
            return try await commands.info()
        case "status", "state":
            return try await commands.status()
        case "ecp", "raw":
            return try await commands.raw(args)
        default:
            if CLIKeys.resolve(words[0]) != nil {
                return try await commands.press(words)
            }
            throw CLIError.usage("Unknown command '\(words[0])'. Run `roam help`.")
        }
    }

    // MARK: - Devices

    private func loadDevices() async {
        guard !devicesLoaded else { return }
        devicesLoaded = true
        let handler = RoamDataHandler.shared
        await handler.initialize()
        let ids = await handler.requestDeviceList() + handler.requestHiddenDeviceList()
        savedDevices = await handler.requestAllDevices(ids)
        primaryId = await handler.requestPrimaryDevice()?.udn
    }

    private func remote(_ options: CLIOptions) async throws -> CLIRemote {
        let target = try await resolveTarget(options.device)
        let key = target.id ?? target.location
        if let existing = remotes[key] { return existing }
        let remote = CLIRemote(target: target, options: options)
        remotes[key] = remote
        return remote
    }

    private func resolveTarget(_ query: String?) async throws -> CLITarget {
        await loadDevices()
        guard let query, !query.isEmpty else {
            let visible = savedDevices.filter { $0.hiddenAt == nil }
            if let device = visible.first(where: { $0.udn == primaryId }) ?? visible.first {
                return CLITarget(device: device)
            }
            if let issue = DatabaseStatusMonitor.shared.issue {
                throw CLIError.device("\(issue.message) Pass -d <ip> to control a device directly.")
            }
            throw CLIError.device("No saved devices. Run `roam scan`, `roam add <ip>`, or pass -d <ip>.")
        }
        if let device = matchDevice(query) {
            return CLITarget(device: device)
        }
        if query.contains(".") || query.contains(":") || query.lowercased().hasSuffix(".local") {
            return CLITarget(host: query)
        }
        let names = savedDevices.map(\.name).joined(separator: ", ")
        throw CLIError.device("No device matches '\(query)'. Saved devices: \(names.isEmpty ? "none" : names)")
    }

    private func matchDevice(_ query: String) -> Device? {
        let lowered = query.lowercased()
        if let exact = savedDevices.first(where: {
            $0.udn == query || $0.serial == query || $0.name.lowercased() == lowered
                || CLITarget(device: $0).host == query || $0.location == query
        }) {
            return exact
        }
        let partial = savedDevices.filter { $0.name.lowercased().contains(lowered) }
        return partial.count == 1 ? partial[0] : nil
    }

    private func deviceJSON(_ device: Device) -> JSONValue {
        [
            "name": .string(device.name),
            "id": .string(device.udn),
            "location": .string(device.location),
            "host": .string(CLITarget(device: device).host),
            "default": .bool(device.udn == primaryId),
            "hidden": .bool(device.hiddenAt != nil),
            "kind": .string(device.kind.rawValue),
            "model": .opt(device.friendlyModelName ?? device.modelName),
            "is_tv": .opt(device.isTV),
            "power_mode": .opt(device.powerMode),
            "firmware": .opt(device.softwareVersion),
            "last_online": .opt(device.lastOnlineAt?.ISO8601Format()),
        ]
    }

    private func listDevices(all: Bool) async throws -> CLIResult {
        await loadDevices()
        let devices = savedDevices.filter { all || $0.hiddenAt == nil }
        let lines = devices.map { device in
            let marker = device.udn == primaryId ? "*" : " "
            let model = device.friendlyModelName ?? device.modelName ?? ""
            let hidden = device.hiddenAt != nil ? " (hidden)" : ""
            return "\(marker) \(device.name)\(hidden)  \(CLITarget(device: device).host)  \(model)  \(device.udn)"
        }
        if devices.isEmpty, let issue = DatabaseStatusMonitor.shared.issue {
            throw CLIError.device(issue.message)
        }
        let text = lines.isEmpty ? "No saved devices. Run `roam scan` or `roam add <ip>`." : lines.joined(separator: "\n")
        return .done(text, ["devices": .array(devices.map(deviceJSON))])
    }

    private func scan() async throws -> CLIResult {
        await loadDevices()
        await performManualDeviceScan(ipv4Actor: DeviceDiscoveryActor(), ssdpActor: DeviceDiscoveryActor())
        devicesLoaded = false
        var result = try await listDevices(all: false)
        let appleTVs = AppleTVCandidates.shared.unpaired(excluding: savedDevices.map(\.udn))
        guard !appleTVs.isEmpty else { return result }
        let lines = appleTVs.map { "  \($0.name)  \($0.host)  (pair it in Roam's Add Device screen)" }
        result.text += "\nApple TVs found, not paired:\n" + lines.joined(separator: "\n")
        return result
    }

    private func add(_ host: String) async throws -> CLIResult {
        await loadDevices()
        let location = CLITarget.normalized(host)
        let id: String
        do {
            id = try await RoamDataHandler.shared.addOrReplaceDevice(location: location)
        } catch {
            throw CLIError.device("Could not add \(host): \(error.localizedDescription)")
        }
        devicesLoaded = false
        await loadDevices()
        guard let device = savedDevices.first(where: { $0.udn == id }) else {
            return .done("Added \(host)", ["id": .string(id)])
        }
        return .done("Added \(device.name) (\(CLITarget(device: device).host))", deviceJSON(device))
    }

    private func use(_ query: String) async throws -> CLIResult {
        await loadDevices()
        guard let device = matchDevice(query) else {
            throw CLIError.device("No saved device matches '\(query)'")
        }
        try await RoamDataHandler.shared.makePrimaryDevice(id: device.udn)
        primaryId = device.udn
        return .done("Default device is now \(device.name)", deviceJSON(device))
    }

    private func voiceRoute(_ args: [String], options: CLIOptions) async throws -> CLIResult {
        var service = "Wi-Fi"
        var clear = false
        var positional: String?
        var index = 0
        while index < args.count {
            let arg = args[index]
            switch arg {
            case "--clear", "--remove":
                clear = true
            case "--service", "-s":
                index += 1
                guard index < args.count else { throw CLIError.usage("--service needs a network service name (for example \"Wi-Fi\")") }
                service = args[index]
            default:
                if arg.hasPrefix("--service=") {
                    service = String(arg.dropFirst("--service=".count))
                } else if arg.hasPrefix("-") {
                    throw CLIError.usage("Unknown option '\(arg)'. Usage: roam voice-route [device|ip] [--service Wi-Fi] [--clear]")
                } else if positional == nil {
                    positional = arg
                } else {
                    throw CLIError.usage("Unexpected argument '\(arg)'. Usage: roam voice-route [device|ip] [--service Wi-Fi] [--clear]")
                }
            }
            index += 1
        }

        if geteuid() == 0 {
            throw CLIError.usage(
                "Run without sudo and pipe to sudo sh instead (Roam's sandbox cannot change network routes directly):\n  roam voice-route | sudo sh"
            )
        }

        if clear {
            let command = TVVoiceRouteSetup.clearCommand(service: service, includeSudo: false)
            let script = """
            # Clear additional routes on \(service)
            \(command)
            """
            if !options.json, isatty(STDOUT_FILENO) != 0 {
                CLIStream.err("# To apply, run: roam voice-route --clear | sudo sh")
            }
            return .done(script, [
                "action": .string("clear"),
                "service": .string(service),
                "command": .string(command),
            ])
        }

        let target = try await resolveVoiceRouteTarget(positional ?? options.device)
        let host = target.host
        let command = TVVoiceRouteSetup.command(host: host, service: service, includeSudo: false)
        let script = """
        # Route Roku TV voice search to \(target.name) (\(host)) on \(service)
        # Replaces any other additional routes previously set on \(service).
        \(command)
        """
        if !options.json, isatty(STDOUT_FILENO) != 0 {
            CLIStream.err("# To apply, run: roam voice-route | sudo sh")
        }
        return .done(script, [
            "action": .string("set"),
            "device": .string(target.name),
            "tvIp": .string(host),
            "destination": .string(WifiRemoteLink.directAddress),
            "subnetMask": .string(TVVoiceRouteSetup.subnetMask),
            "service": .string(service),
            "command": .string(command),
        ])
    }

    private func resolveVoiceRouteTarget(_ query: String?) async throws -> CLITarget {
        if let query, !query.isEmpty {
            let target = try await resolveTarget(query)
            if let device = target.device, device.isAppleTV {
                throw CLIError.device("'\(device.name)' is an Apple TV. Voice-search forwarding is only needed for Roku TVs.")
            }
            return target
        }

        await loadDevices()
        let rokus = savedDevices.filter { $0.hiddenAt == nil && !$0.isAppleTV }
        if let primary = rokus.first(where: { $0.udn == primaryId }) {
            return CLITarget(device: primary)
        }
        for device in rokus {
            guard await TVVoiceSettingsRows.applies(to: device.location) else { continue }
            return CLITarget(device: device)
        }
        if let first = rokus.first {
            return CLITarget(device: first)
        }
        throw CLIError.device("No saved Roku devices found. Pass a TV IP address, e.g. roam voice-route 192.168.1.42 | sudo sh")
    }

    private func installCLI(_ args: [String], options: CLIOptions) throws -> CLIResult {
        var system = false
        var uninstall = false
        var customDir: String?
        var index = 0
        while index < args.count {
            let arg = args[index]
            switch arg {
            case "--system":
                system = true
            case "--uninstall", "--remove":
                uninstall = true
            case "--dir", "-d":
                index += 1
                guard index < args.count else { throw CLIError.usage("--dir needs a directory path") }
                customDir = args[index]
            default:
                if arg.hasPrefix("--dir=") {
                    customDir = String(arg.dropFirst("--dir=".count))
                } else {
                    throw CLIError.usage("Unknown option '\(arg)'. Usage: roam install-cli [--system | --dir <path> | --uninstall]")
                }
            }
            index += 1
        }

        let binary = Bundle.main.executablePath ?? "/Applications/Roam.app/Contents/MacOS/Roam"
        let quotedBinary = Self.shellQuoted(binary)
        let invoked = Self.shellToken(binary)

        if uninstall {
            let script = """
            # Remove roam CLI symlinks pointing to Roam.app
            removed=0
            for p in "$HOME/.local/bin/roam" "$HOME/bin/roam" /opt/homebrew/bin/roam /usr/local/bin/roam; do
              if [ -L "$p" ]; then
                target=$(readlink "$p")
                case "$target" in
                  */Contents/MacOS/Roam)
                    rm -f "$p"
                    echo "Removed $p"
                    removed=1
                    ;;
                esac
              fi
            done
            if [ "$removed" -eq 0 ]; then
              echo "No roam symlink found in user or local bin directories."
            fi
            """
            if !options.json, isatty(STDOUT_FILENO) != 0 {
                CLIStream.err("# To uninstall, run: roam install-cli --uninstall | sh")
            }
            return .done(script, ["action": .string("uninstall"), "script": .string(script)])
        }

        if let dir = customDir {
            let quotedDir = Self.shellQuoted(dir)
            let script = """
            # Install the roam command line tool
            mkdir -p \(quotedDir)
            ln -sf \(quotedBinary) \(quotedDir)/roam
            echo "Installed at \(dir)/roam"
            """
            if !options.json, isatty(STDOUT_FILENO) != 0 {
                CLIStream.err("# To install, run: \(invoked) install-cli --dir \(Self.shellToken(dir)) | sh")
            }
            return .done(script, [
                "action": .string("install"),
                "dir": .string(dir),
                "binary": .string(binary),
                "script": .string(script),
            ])
        }

        if system {
            let script = """
            # Install the roam command line tool system-wide
            mkdir -p /usr/local/bin
            ln -sf \(quotedBinary) /usr/local/bin/roam
            echo "Installed at /usr/local/bin/roam"
            """
            if !options.json, isatty(STDOUT_FILENO) != 0 {
                CLIStream.err("# To install, run: \(invoked) install-cli --system | sudo sh")
            }
            return .done(script, [
                "action": .string("install"),
                "scope": .string("system"),
                "dir": .string("/usr/local/bin"),
                "binary": .string(binary),
                "script": .string(script),
            ])
        }

        let script = """
        # Install the roam command line tool into a writable directory on PATH (no sudo)
        dir=""
        for p in "$HOME/.local/bin" "$HOME/bin" /opt/homebrew/bin /usr/local/bin; do
          case ":$PATH:" in
            *":$p:"*)
              if [ -w "$p" ]; then
                dir="$p"
                break
              fi
              ;;
          esac
        done
        if [ -z "$dir" ]; then
          dir="$HOME/.local/bin"
          mkdir -p "$dir"
        fi
        ln -sf \(quotedBinary) "$dir/roam"
        echo "Installed at $dir/roam"
        case ":$PATH:" in
          *":$dir:"*) ;;
          *) echo "Add to your PATH: export PATH=\\"$dir:\\$PATH\\"" ;;
        esac
        """
        if !options.json, isatty(STDOUT_FILENO) != 0 {
            CLIStream.err("# To install, run: \(invoked) install-cli | sh")
        }
        return .done(script, [
            "action": .string("install"),
            "scope": .string("user"),
            "binary": .string(binary),
            "script": .string(script),
        ])
    }

    private static func shellQuoted(_ value: String) -> String {
        "'\(value.replacingOccurrences(of: "'", with: "'\\''"))'"
    }

    private static func shellToken(_ value: String) -> String {
        let safe = !value.isEmpty
            && value.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "/._-".contains($0)) }
        return safe ? value : shellQuoted(value)
    }

    // MARK: - Parsing

    static func parseOptions(_ args: [String], into options: inout CLIOptions) throws -> [String] {
        var words: [String] = []
        var index = 0
        var literal = false
        func value(_ flag: String) throws -> String {
            index += 1
            guard index < args.count else { throw CLIError.usage("\(flag) needs a value") }
            return args[index]
        }
        while index < args.count {
            let arg = args[index]
            if literal || words.first.map({ ["type", "text", "textedit", "search"].contains($0) && !arg.hasPrefix("--") }) == true {
                words.append(arg)
                index += 1
                continue
            }
            switch arg {
            case "--": literal = true
            case "-d", "--device": options.device = try value(arg)
            case "--json", "-j": options.json = true
            case "-v", "--verbose": options.verbose = true
            case "--http": options.forceHTTP = true
            case "--keep-going", "-k": options.keepGoing = true
            case "--timeout":
                let seconds = try duration(try value(arg))
                options.requestTimeout = seconds
                options.connectTimeout = seconds
            default:
                if arg.hasPrefix("--device=") {
                    options.device = String(arg.dropFirst("--device=".count))
                } else {
                    words.append(arg)
                }
            }
            index += 1
        }
        return words
    }

    static func label(_ words: [String]) -> String {
        words.map { $0.isEmpty || $0.contains(where: \.isWhitespace) ? "\"\($0)\"" : $0 }.joined(separator: " ")
    }

    /// `2`, `2s`, `1.5s` and `300ms`.
    static func duration(_ raw: String?) throws -> Double {
        guard let raw = raw?.lowercased() else { throw CLIError.usage("Expected a duration like 2s or 300ms") }
        let parsed: Double? = if raw.hasSuffix("ms") {
            Double(raw.dropLast(2)).map { $0 / 1000 }
        } else if raw.hasSuffix("s") {
            Double(raw.dropLast())
        } else {
            Double(raw)
        }
        guard let parsed, parsed >= 0 else { throw CLIError.usage("'\(raw)' is not a duration like 2s or 300ms") }
        return parsed
    }
}

/// Splits batch scripts into statements on newlines and `;`, with shell-style quoting.
enum CLITokenizer {
    static func statements(_ script: String) throws -> [[String]] {
        var statements: [[String]] = []
        var words: [String] = []
        var word = ""
        var inWord = false
        var quote: Character?
        var escaped = false
        var comment = false

        func endWord() {
            if inWord { words.append(word) }
            word = ""
            inWord = false
        }
        func endStatement() {
            endWord()
            if !words.isEmpty { statements.append(words) }
            words = []
        }

        for char in script {
            if comment {
                if char == "\n" { comment = false; endStatement() }
                continue
            }
            if escaped {
                word.append(char == "n" && quote == "\"" ? "\n" : char)
                inWord = true
                escaped = false
                continue
            }
            if let open = quote {
                if char == open {
                    quote = nil
                } else if char == "\\" && open == "\"" {
                    escaped = true
                } else {
                    word.append(char)
                }
                continue
            }
            switch char {
            case "\\": escaped = true
            case "\"", "'": quote = char; inWord = true
            case " ", "\t": endWord()
            case "\n", ";": endStatement()
            case "#" where !inWord: comment = true
            default: word.append(char); inWord = true
            }
        }
        if quote != nil { throw CLIError.usage("Unclosed quote in batch") }
        endStatement()
        return statements
    }
}
#endif
