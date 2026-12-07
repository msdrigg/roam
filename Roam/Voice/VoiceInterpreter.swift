import Foundation

/// Transport commands a recipe can ask for. The executor decides how each one
/// reaches the TV, see `VoiceTransportRoutes`.
enum VoiceTransportCommand: String, CaseIterable, Sendable {
    case pause
    case play
    case resume
    case rewind
    case fastForward
    case next
    case replay
    case startOver
}

struct VoiceApp: Equatable, Sendable {
    let id: String
    let name: String
}

enum VoiceAction: Equatable, Sendable {
    case search(query: String)
    case launch(app: VoiceApp, spoken: String)
    case transport(VoiceTransportCommand)
    case key(RemoteButton)
    /// Any other intent the TV implements itself, for recipes that need one.
    case deviceIntent(VoiceDeviceIntent)
}

struct VoiceActionPlan: Equatable, Sendable {
    let transcript: String
    let recipeId: String
    let actions: [VoiceAction]
    /// Set when a recipe matched but could not resolve its slot and fell back,
    /// for example "open" with no installed app close to the spoken name.
    var fallbackReason: String?
}

/// What a recipe sees: the spoken words, both as recognised and folded for
/// matching, with filler words already removed.
struct VoiceUtterance: Sendable {
    struct Word: Sendable {
        let original: String
        let folded: String
    }

    let raw: String
    let words: [Word]

    var folded: String { words.map(\.folded).joined(separator: " ") }
    var original: String { words.map(\.original).joined(separator: " ") }

    init(_ raw: String, phrasebook: VoicePhrasebook, keepLeadingWhen: ([Word]) -> Bool = { _ in false }) {
        self.raw = raw
        var words = VoiceUtterance.tokenize(raw, locale: phrasebook.locale)
        Self.strip(&words, fillers: phrasebook.trailingFillers, fromStart: false)
        Self.strip(&words, fillers: phrasebook.leadingFillers, fromStart: true, stopWhen: keepLeadingWhen)
        self.words = words
    }

    static func tokenize(_ text: String, locale: Locale) -> [Word] {
        let spaced = text
            .replacingOccurrences(of: "&", with: " and ")
            .replacingOccurrences(of: "+", with: " plus ")
        return spaced
            .components(separatedBy: CharacterSet.whitespacesAndNewlines)
            .compactMap { piece -> Word? in
                let trimmed = piece.trimmingCharacters(in: .punctuationCharacters.union(.symbols))
                    .replacingOccurrences(of: "\u{2019}", with: "'")
                guard !trimmed.isEmpty else { return nil }
                let folded = trimmed.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: locale)
                    .lowercased()
                    .filter { $0.isLetter || $0.isNumber || $0 == "'" }
                guard !folded.isEmpty else { return nil }
                return Word(original: trimmed, folded: folded)
            }
    }

    private static func strip(
        _ words: inout [Word], fillers: [[String]], fromStart: Bool, stopWhen: ([Word]) -> Bool = { _ in false }
    ) {
        var changed = true
        while changed {
            if fromStart, stopWhen(words) { return }
            changed = false
            for filler in fillers where !filler.isEmpty && filler.count < words.count {
                let slice = fromStart ? Array(words.prefix(filler.count)) : Array(words.suffix(filler.count))
                if slice.map(\.folded) == filler {
                    words = fromStart ? Array(words.dropFirst(filler.count)) : Array(words.dropLast(filler.count))
                    changed = true
                    break
                }
            }
        }
    }
}

struct VoiceContext: Sendable {
    let apps: [VoiceApp]
    let phrasebook: VoicePhrasebook
}

/// One kind of command. A recipe owns its trigger phrases (looked up in the
/// phrasebook by `id`), extracts its slots, and returns a plan, or nil to let
/// the next recipe try.
protocol VoiceRecipe: Sendable {
    var id: String { get }
    func plan(for utterance: VoiceUtterance, context: VoiceContext) -> VoiceActionPlan?
}

/// A phrase template such as `search for {query}` or `pause the? show`.
/// Words ending in `?` are optional, `{name}` captures one or more words.
struct VoiceTemplate: Sendable, Hashable {
    enum Token: Sendable, Hashable {
        case word(String)
        case optional(String)
        case slot(String)
    }

    let tokens: [Token]

    var literalCount: Int {
        tokens.filter { if case .slot = $0 { false } else { true } }.count
    }

    init(_ template: String) {
        tokens = template.split(separator: " ").map { part in
            if part.hasPrefix("{") && part.hasSuffix("}") {
                return .slot(String(part.dropFirst().dropLast()))
            }
            if part.hasSuffix("?") {
                return .optional(String(part.dropLast()))
            }
            return .word(String(part))
        }
    }

    /// Slot values keyed by name, using the words as recognised, or nil.
    func match(_ words: [VoiceUtterance.Word]) -> [String: String]? {
        var captures: [String: Range<Int>] = [:]
        guard match(tokenIndex: 0, wordIndex: 0, words: words, captures: &captures) else {
            return nil
        }
        return captures.mapValues { range in
            words[range].map(\.original).joined(separator: " ")
        }
    }

    private func match(
        tokenIndex: Int, wordIndex: Int, words: [VoiceUtterance.Word], captures: inout [String: Range<Int>]
    ) -> Bool {
        guard tokenIndex < tokens.count else { return wordIndex == words.count }
        switch tokens[tokenIndex] {
        case .word(let literal):
            guard wordIndex < words.count, words[wordIndex].folded == literal else { return false }
            return match(tokenIndex: tokenIndex + 1, wordIndex: wordIndex + 1, words: words, captures: &captures)
        case .optional(let literal):
            if wordIndex < words.count, words[wordIndex].folded == literal,
                match(tokenIndex: tokenIndex + 1, wordIndex: wordIndex + 1, words: words, captures: &captures)
            {
                return true
            }
            return match(tokenIndex: tokenIndex + 1, wordIndex: wordIndex, words: words, captures: &captures)
        case .slot(let name):
            guard wordIndex < words.count else { return false }
            // Shortest capture first, so a trailing literal ("{app} app") can still match.
            for end in (wordIndex + 1)...words.count {
                captures[name] = wordIndex..<end
                if match(tokenIndex: tokenIndex + 1, wordIndex: end, words: words, captures: &captures) {
                    return true
                }
            }
            captures[name] = nil
            return false
        }
    }
}

/// Runs recipes in order. The first plan wins, and speech no recipe claims
/// becomes a search for the whole phrase.
struct VoiceInterpreter: Sendable {
    let recipes: [any VoiceRecipe]

    static let standard = VoiceInterpreter(recipes: [
        RemoteKeyRecipe(),
        TransportRecipe(),
        LaunchAppRecipe(),
        SearchRecipe(),
    ])

    func interpret(_ transcript: String, apps: [VoiceApp], locale: Locale) -> VoiceActionPlan? {
        let phrasebook = VoicePhrasebook.forLocale(locale)
        let utterance = VoiceUtterance(transcript, phrasebook: phrasebook) { words in
            LaunchAppRecipe.bareMatch(
                for: words.map(\.original).joined(separator: " "), in: apps, phrasebook: phrasebook) != nil
        }
        guard !utterance.words.isEmpty,
            !phrasebook.leadingFillers.contains(utterance.words.map(\.folded))
        else { return nil }
        if phrasebook.firstMatch(VoicePhraseKey.incomplete, in: utterance) != nil {
            return nil
        }
        let context = VoiceContext(apps: apps, phrasebook: phrasebook)
        for recipe in recipes {
            if let plan = recipe.plan(for: utterance, context: context) {
                return plan
            }
        }
        return VoiceActionPlan(
            transcript: transcript,
            recipeId: SearchRecipe.fallbackId,
            actions: [.search(query: utterance.original)]
        )
    }
}

extension VoicePhrasebook {
    func firstMatch(_ recipeKey: String, in utterance: VoiceUtterance) -> [String: String]? {
        for template in templates(for: recipeKey) {
            if let captures = template.match(utterance.words) {
                return captures
            }
        }
        return nil
    }
}
