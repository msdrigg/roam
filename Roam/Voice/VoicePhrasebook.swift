import Foundation

/// Trigger phrases for one language. Recipes look up their templates by key,
/// so adding a language means adding a phrasebook here and nothing else.
/// Templates match whole utterances after fillers are stripped; see
/// `VoiceTemplate` for the syntax. Matching works on space separated words,
/// so a language written without spaces needs its own tokenizer first.
struct VoicePhrasebook: Sendable {
    let languageCode: String
    let locale: Locale
    let leadingFillers: [[String]]
    let trailingFillers: [[String]]
    /// Trailing words dropped from a spoken app name ("the netflix app").
    let appNameNoise: [String]
    private let compiled: [String: [VoiceTemplate]]

    init(
        languageCode: String,
        leadingFillers: [String],
        trailingFillers: [String],
        appNameNoise: [String],
        phrases: [String: [String]]
    ) {
        self.languageCode = languageCode
        self.locale = Locale(identifier: languageCode)
        self.leadingFillers = leadingFillers.map { $0.split(separator: " ").map(String.init) }
        self.trailingFillers = trailingFillers.map { $0.split(separator: " ").map(String.init) }
        self.appNameNoise = appNameNoise
        // More literal words first, so "find me {query}" wins over "find {query}".
        self.compiled = phrases.mapValues { templates in
            templates.map(VoiceTemplate.init).enumerated()
                .sorted { ($1.element.literalCount, $0.offset) < ($0.element.literalCount, $1.offset) }
                .map(\.element)
        }
    }

    func templates(for key: String) -> [VoiceTemplate] {
        compiled[key] ?? []
    }

    static let all: [VoicePhrasebook] = [.english]

    static func forLocale(_ locale: Locale) -> VoicePhrasebook {
        let code = locale.language.languageCode?.identifier ?? "en"
        return all.first { $0.languageCode == code } ?? .english
    }
}

enum VoicePhraseKey {
    static let incomplete = "incomplete"
    static let search = "search"
    static let launch = "launch"
    static let launchWeak = "launch.weak"

    static func key(_ button: RemoteButton) -> String { "key.\(button.rawValue)" }
    static func transport(_ command: VoiceTransportCommand) -> String { "transport.\(command.rawValue)" }
}

extension VoicePhrasebook {
    static let english = VoicePhrasebook(
        languageCode: "en",
        leadingFillers: [
            "hey roku", "ok roku", "okay roku", "roku", "hey", "um", "uh", "so", "now", "please",
            "can you", "could you", "would you", "will you", "can you please", "could you please",
            "i want to", "i'd like to", "i would like to", "let's", "lets", "go ahead and",
        ],
        trailingFillers: [
            "please", "now", "for me", "thanks", "thank you", "on roku", "on the roku",
        ],
        appNameNoise: ["app", "application", "channel"],
        phrases: [
            VoicePhraseKey.key(.home): [
                "home", "go home", "go to home", "go to the? home screen", "home screen", "take me home",
                "main menu", "go to the? main menu",
            ],
            VoicePhraseKey.key(.back): ["back", "go back", "previous screen", "go to the? previous screen"],
            VoicePhraseKey.key(.mute): [
                "mute", "mute it", "mute the? tv", "mute the? sound", "mute the? volume", "unmute",
                "unmute it", "unmute the? tv", "unmute the? sound", "turn the? sound off", "turn the? sound on",
            ],
            VoicePhraseKey.key(.volumeUp): [
                "volume up", "turn it up", "turn up the? volume", "turn the? volume up", "louder",
                "make it louder", "raise the? volume", "increase the? volume",
            ],
            VoicePhraseKey.key(.volumeDown): [
                "volume down", "turn it down", "turn down the? volume", "turn the? volume down", "quieter",
                "softer", "make it quieter", "lower the? volume", "decrease the? volume",
            ],
            VoicePhraseKey.key(.power): ["power", "toggle power", "press power", "power button"],
            VoicePhraseKey.key(.powerOff): [
                "power off", "turn off", "turn it off", "turn off the? tv", "turn the? tv off", "switch off the? tv",
                "switch the? tv off",
            ],
            VoicePhraseKey.key(.powerOn): [
                "power on", "turn on", "turn it on", "turn on the? tv", "turn the? tv on", "switch on the? tv",
                "switch the? tv on",
            ],
            VoicePhraseKey.transport(.pause): [
                "pause", "pause it", "pause this", "pause that", "pause the? show", "pause the? movie",
                "pause the? video", "pause the? episode", "pause playback", "stop", "stop it", "stop playing",
                "stop playback", "hold on",
            ],
            VoicePhraseKey.transport(.play): [
                "play", "play it", "start playing", "start playback", "press play", "hit play",
            ],
            VoicePhraseKey.transport(.resume): [
                "resume", "resume it", "resume playback", "resume playing", "continue", "continue playing",
                "continue watching", "keep playing", "keep going", "unpause", "un pause", "unpause it",
            ],
            VoicePhraseKey.transport(.rewind): [
                "rewind", "rewind it", "rewind a bit", "rewind the? show", "rewind the? movie", "rewind the? video",
                "go back a bit",
            ],
            VoicePhraseKey.transport(.fastForward): [
                "fast forward", "fastforward", "fast forward it", "forward", "skip ahead", "skip forward",
                "go forward", "fast forward a bit",
            ],
            VoicePhraseKey.transport(.next): [
                "next", "skip", "skip it", "skip this", "next episode", "next one", "next video", "skip episode",
                "skip this episode", "skip to the? next episode", "play the? next episode", "go to the? next episode",
            ],
            VoicePhraseKey.transport(.replay): [
                "replay", "instant replay", "replay that", "replay it", "say that again", "what did they say",
                "what did he say", "what did she say",
            ],
            VoicePhraseKey.transport(.startOver): [
                "start over", "start it over", "start again", "restart", "restart it", "restart the? show",
                "restart the? movie", "start from the beginning", "play from the beginning",
                "go back to the beginning", "from the beginning",
            ],
            VoicePhraseKey.launch: [
                "open {app}", "open up {app}", "launch {app}", "go to {app}", "start {app}", "switch to {app}",
                "change to {app}", "bring up {app}", "load {app}", "run {app}", "take me to {app}",
            ],
            VoicePhraseKey.launchWeak: ["play {app}", "watch {app}", "put on {app}", "show {app}"],
            VoicePhraseKey.search: [
                "search for {query}", "search {query}", "search roku for {query}", "find {query}",
                "find me {query}", "look up {query}", "look for {query}", "show me {query}", "play {query}",
                "watch {query}", "put on {query}",
            ],
            VoicePhraseKey.incomplete: [
                "search", "search for", "find", "find me", "look up", "look for", "open", "launch", "go to",
                "watch", "show me", "switch to", "start",
            ],
        ]
    )
}
