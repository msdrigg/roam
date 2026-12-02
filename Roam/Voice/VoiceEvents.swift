import Foundation

/// An intent the TV runs itself when it arrives in a `device_implemented`
/// voice event. Entities are kept as string maps, which covers every entity
/// shape seen so far (`roku_channel`).
struct VoiceDeviceIntent: Equatable, Sendable {
    let intent: String
    let transcription: String
    var entities: [String: [[String: String]]] = [:]
    let isDestructive: Bool

    static func launch(app: VoiceApp, spoken: String, transcription: String) -> VoiceDeviceIntent {
        VoiceDeviceIntent(
            intent: "core.launch",
            transcription: transcription.lowercased(),
            entities: ["roku_channel": [["channelId": app.id, "value": app.name, "literal": spoken.lowercased()]]],
            isDestructive: true
        )
    }
}

/// Builds the `param-events` value of `send-voice-events`: a JSON array,
/// sent as a string, holding one hand-built `device_implemented` event. The
/// TV accepts it with fresh random ids and no cloud session behind them.
/// Shape: docs/notes/roku-ecp-protocol/Readme.md, "Hand-built commands that work".
enum VoiceEventBuilder {
    private struct Event: Encodable {
        let created: Int64
        let id: String
        let name = "device_implemented"
        let parameters: Parameters
    }

    private struct Parameters: Encodable {
        let isDestructive: Bool
        let intent: Intent

        enum CodingKeys: String, CodingKey {
            case isDestructive = "is_destructive"
            case intent
        }
    }

    private struct Intent: Encodable {
        let intent: String
        let transcription: String
        let simpleQuery: String
        let entities: [String: [[String: String]]]
        let fulfillments = ["irs": [String: String]()]
        let id: String
        let score = 1
        let version = 2
        let chosen = false
        let cultureCode: String
        let sources = ["DLUNLUClient"]
        let confidences = ["DLUNLUClient": 1]
        let containsGuardwords = false
        let dnlu = "cache"
        let metadata = [String: String]()

        enum CodingKeys: String, CodingKey {
            case intent, transcription, entities, fulfillments, id, score, version, chosen, sources, confidences, dnlu,
                metadata
            case simpleQuery = "simple_query"
            case cultureCode = "culture_code"
            case containsGuardwords = "contains_guardwords"
        }
    }

    static func eventsJSON(
        for intent: VoiceDeviceIntent, cultureCode: String, created: Date, makeId: () -> UUID
    ) throws -> String {
        let event = Event(
            created: Int64((created.timeIntervalSince1970 * 1000).rounded()),
            id: makeId().uuidString.lowercased(),
            parameters: Parameters(
                isDestructive: intent.isDestructive,
                intent: Intent(
                    intent: intent.intent,
                    transcription: intent.transcription,
                    simpleQuery: intent.transcription,
                    entities: intent.entities,
                    id: makeId().uuidString.lowercased(),
                    cultureCode: cultureCode
                )
            )
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(bytes: try encoder.encode([event]), encoding: .utf8) ?? "[]"
    }

    /// `en_US` style, as the cloud sends it.
    static func cultureCode(for locale: Locale) -> String {
        let language = locale.language.languageCode?.identifier ?? "en"
        let region = locale.region?.identifier ?? (language == "en" ? "US" : language.uppercased())
        return "\(language)_\(region)"
    }
}
