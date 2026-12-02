import Foundation

/// Remote keys Roam already has a button for.
struct RemoteKeyRecipe: VoiceRecipe {
    let id = "key"
    static let buttons: [RemoteButton] = [.home, .back, .mute, .volumeUp, .volumeDown, .powerOff, .powerOn, .power]
    /// One volume step is too small to notice from across the room.
    static let volumeSteps = 3

    func plan(for utterance: VoiceUtterance, context: VoiceContext) -> VoiceActionPlan? {
        for button in Self.buttons where context.phrasebook.firstMatch(VoicePhraseKey.key(button), in: utterance) != nil {
            let count = (button == .volumeUp || button == .volumeDown) ? Self.volumeSteps : 1
            return VoiceActionPlan(
                transcript: utterance.raw,
                recipeId: "\(id).\(button.rawValue)",
                actions: Array(repeating: .key(button), count: count)
            )
        }
        return nil
    }
}

struct TransportRecipe: VoiceRecipe {
    let id = "transport"

    func plan(for utterance: VoiceUtterance, context: VoiceContext) -> VoiceActionPlan? {
        for command in VoiceTransportCommand.allCases
        where context.phrasebook.firstMatch(VoicePhraseKey.transport(command), in: utterance) != nil {
            return VoiceActionPlan(
                transcript: utterance.raw, recipeId: "\(id).\(command.rawValue)", actions: [.transport(command)])
        }
        return nil
    }
}

/// "open X" and friends. X is matched against the TV's installed apps; with
/// no good match the recipe searches for X instead. Weak verbs ("play X",
/// "watch X") only launch on a strong match and otherwise leave the phrase
/// to `SearchRecipe`.
struct LaunchAppRecipe: VoiceRecipe {
    let id = "launch"
    static let launchThreshold = 0.75
    static let weakVerbThreshold = 0.9

    func plan(for utterance: VoiceUtterance, context: VoiceContext) -> VoiceActionPlan? {
        if let spoken = context.phrasebook.firstMatch(VoicePhraseKey.launch, in: utterance)?["app"] {
            let name = cleanAppName(spoken, phrasebook: context.phrasebook)
            if let match = VoiceAppMatcher.bestMatch(for: name, in: context.apps),
                match.score >= Self.launchThreshold
            {
                return VoiceActionPlan(
                    transcript: utterance.raw, recipeId: id, actions: [.launch(app: match.app, spoken: name)])
            }
            return VoiceActionPlan(
                transcript: utterance.raw,
                recipeId: id,
                actions: [.search(query: name)],
                fallbackReason: "no installed app matched"
            )
        }
        if let spoken = context.phrasebook.firstMatch(VoicePhraseKey.launchWeak, in: utterance)?["app"] {
            let name = cleanAppName(spoken, phrasebook: context.phrasebook)
            if let match = VoiceAppMatcher.bestMatch(for: name, in: context.apps),
                match.score >= Self.weakVerbThreshold
            {
                return VoiceActionPlan(
                    transcript: utterance.raw, recipeId: "\(id).weak",
                    actions: [.launch(app: match.app, spoken: name)])
            }
        }
        return nil
    }

    private func cleanAppName(_ spoken: String, phrasebook: VoicePhrasebook) -> String {
        var words = spoken.split(separator: " ").map(String.init)
        while words.count > 1, let last = words.last, phrasebook.appNameNoise.contains(last.lowercased()) {
            words.removeLast()
        }
        if words.count > 1, words.first?.lowercased() == "the" {
            words.removeFirst()
        }
        return words.joined(separator: " ")
    }
}

struct SearchRecipe: VoiceRecipe {
    let id = "search"
    static let fallbackId = "search.bare"

    func plan(for utterance: VoiceUtterance, context: VoiceContext) -> VoiceActionPlan? {
        guard let query = context.phrasebook.firstMatch(VoicePhraseKey.search, in: utterance)?["query"] else {
            return nil
        }
        return VoiceActionPlan(transcript: utterance.raw, recipeId: id, actions: [.search(query: query)])
    }
}

/// Matches a spoken app name against installed apps, tolerating recogniser
/// near misses and the short names people use for streaming services.
enum VoiceAppMatcher {
    struct Match: Equatable {
        let app: VoiceApp
        let score: Double
    }

    /// Spoken short forms, keyed by folded spoken form, valued by folded app names they stand for.
    static let aliases: [String: [String]] = [
        "hbo": ["hbo max", "max"],
        "hbo max": ["max"],
        "max": ["hbo max"],
        "disney": ["disney plus"],
        "prime": ["prime video", "amazon prime video"],
        "amazon": ["prime video", "amazon prime video"],
        "amazon prime": ["prime video", "amazon prime video"],
        "amazon video": ["prime video"],
        "paramount": ["paramount plus"],
        "peacock": ["peacock tv"],
        "apple tv plus": ["apple tv"],
        "roku channel": ["the roku channel"],
        "spotify": ["spotify music"],
        "youtube tv": ["youtube tv"],
        "pluto": ["pluto tv"],
        "sling": ["sling tv"],
        "fox": ["fox one"],
        // How the on-device recogniser hears "Tubi" in scripts/voice-check.sh.
        "to be": ["tubi"],
        "2b": ["tubi"],
        "qb": ["tubi"],
        "tuby": ["tubi"],
    ]

    static func bestMatch(for spoken: String, in apps: [VoiceApp]) -> Match? {
        let query = fold(spoken)
        guard !query.isEmpty else { return nil }
        let scored = apps.map { Match(app: $0, score: score(query: query, appName: $0.name)) }
        return scored.max { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score < rhs.score }
            return lhs.app.name.count > rhs.app.name.count
        }
    }

    static func score(query: String, appName: String) -> Double {
        let forms = nameForms(appName)
        var best = 0.0
        for form in forms {
            best = max(best, score(query: query, form: form))
        }
        if let aliasTargets = aliases[query], forms.contains(where: aliasTargets.contains) {
            best = max(best, 0.97)
        }
        return best
    }

    private static func score(query: String, form: String) -> Double {
        if query == form { return 1 }
        let compactQuery = query.replacingOccurrences(of: " ", with: "")
        let compactForm = form.replacingOccurrences(of: " ", with: "")
        if compactQuery == compactForm { return 0.96 }
        let queryWords = query.split(separator: " ")
        let formWords = form.split(separator: " ")
        if formWords.starts(with: queryWords) { return 0.9 }
        if Set(queryWords).isSubset(of: Set(formWords)) { return 0.85 }
        if phonetic(compactQuery) == phonetic(compactForm) { return 0.88 }
        let distance = levenshtein(Array(compactQuery), Array(compactForm))
        let similarity = 1 - Double(distance) / Double(max(compactQuery.count, compactForm.count))
        return similarity * 0.92
    }

    /// The full folded name plus the part before a subtitle, so
    /// "Tubi - Free Movies & TV" is also "tubi".
    static func nameForms(_ name: String) -> [String] {
        var forms = [fold(name)]
        for separator in [" - ", ": ", " | ", " ("] {
            if let range = name.range(of: separator) {
                forms.append(fold(String(name[..<range.lowerBound])))
            }
        }
        return forms.filter { !$0.isEmpty }
    }

    static func fold(_ text: String) -> String {
        var words = VoiceUtterance.tokenize(text, locale: Locale(identifier: "en_US")).map(\.folded)
        if words.count > 1, words.first == "the" {
            words.removeFirst()
        }
        return words.joined(separator: " ")
    }

    /// Folds spellings that sound alike, so a recogniser's "Netflicks"
    /// still finds Netflix.
    static func phonetic(_ text: String) -> String {
        var folded = text
        for (from, to) in [("ph", "f"), ("cks", "x"), ("ks", "x"), ("cs", "x"), ("ck", "k"), ("qu", "kw"), ("z", "s")] {
            folded = folded.replacingOccurrences(of: from, with: to)
        }
        var result = ""
        for character in folded where character != result.last {
            result.append(character)
        }
        return result
    }

    static func levenshtein(_ lhs: [Character], _ rhs: [Character]) -> Int {
        if lhs.isEmpty { return rhs.count }
        if rhs.isEmpty { return lhs.count }
        var previous = Array(0...rhs.count)
        for (i, left) in lhs.enumerated() {
            var current = [i + 1] + Array(repeating: 0, count: rhs.count)
            for (j, right) in rhs.enumerated() {
                current[j + 1] = min(previous[j + 1] + 1, current[j] + 1, previous[j] + (left == right ? 0 : 1))
            }
            previous = current
        }
        return previous[rhs.count]
    }
}
