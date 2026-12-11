import OSLog

enum ECPResponseMessage: Decodable {
    case notify(ECPNotification)
    case response(ECPResponse)

    init(from decoder: any Decoder) throws {
        // Decode responseiddecoder and
        do {
            self = .response(try ECPResponse(from: decoder))
            return
        } catch {}

        self = .notify(try .init(from: decoder))
    }
}

enum ECPNotification: Decodable {
    case texteditChanged(TextEditState)
    case texteditOpened(TextEditState)
    case texteditClosed
    /// Any other event, such as `power-mode-changed`, with its fields as text.
    case other(type: String, fields: [String: String])

    enum NotifyCodingKey: String, CodingKey {
        case notify
    }
    enum NotifyType: String, Decodable {
        case texteditOpened = "textedit-opened"
        case texteditClosed = "textedit-closed"
        case texteditChanged = "textedit-changed"
    }

    var notifyName: String {
        switch self {
        case .texteditChanged:
            return NotifyType.texteditChanged.rawValue
        case .texteditOpened:
            return NotifyType.texteditOpened.rawValue
        case .texteditClosed:
            return NotifyType.texteditClosed.rawValue
        case .other(let type, _):
            return type
        }
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: NotifyCodingKey.self)
        let name = try container.decode(String.self, forKey: .notify)
        guard let notify = NotifyType(rawValue: name) else {
            let fields = try decoder.container(keyedBy: AnyKey.self)
            var values: [String: String] = [:]
            for key in fields.allKeys where key.stringValue != "notify" {
                if let text = try? fields.decode(String.self, forKey: key) {
                    values[key.stringValue] = text
                } else if let number = try? fields.decode(Double.self, forKey: key) {
                    values[key.stringValue] = number == number.rounded() ? String(Int(number)) : String(number)
                } else if let flag = try? fields.decode(Bool.self, forKey: key) {
                    values[key.stringValue] = String(flag)
                }
            }
            self = .other(type: name, fields: values)
            return
        }

        switch notify {
        case .texteditChanged:
            self = .texteditChanged(try .init(from: decoder))
        case .texteditOpened:
            self = .texteditOpened(try .init(from: decoder))
        case .texteditClosed:
            self = .texteditClosed
        }
    }
}

enum ECPRequestMessage: Encodable {
    case configureAudio(ConfigureAudioRequest)
    case launchApp(AppLaunchRequest)
    case queryActiveApp(ActiveAppQueryRequest)
    case queryTexteditState(TexteditStateQueryRequest)
    case keyPress(KeyPressRequest)
    case setTexteditState(SetTexteditStateRequest)
    case queryDeviceApps(QueryApps)
    case queryDeviceInfo(QueryDeviceInfo)
    case queryDeviceCapabilities(QueryAudioDevice)
    case queryAppIcon(QueryAppIcon)
    case requestEventsNotify(EventsNotifyRequest)
    case custom(CustomRequest)
    case queryVoiceServiceInfo(QueryVoiceServiceInfo)
    case requestVoiceService(VoiceServiceRequest)
    case search(SearchRequest)

    var requestId: String {
        switch self {
        case .configureAudio(let req): req.requestId
        case .keyPress(let req): req.requestId
        case .launchApp(let req): req.requestId
        case .queryActiveApp(let req): req.requestId
        case .queryTexteditState(let req): req.requestId
        case .setTexteditState(let req): req.requestId
        case .queryAppIcon(let req): req.requestId
        case .queryDeviceApps(let req): req.requestId
        case .queryDeviceInfo(let req): req.requestId
        case .queryDeviceCapabilities(let req): req.requestId
        case .requestEventsNotify(let req): req.requestId
        case .custom(let req): req.requestId
        case .queryVoiceServiceInfo(let req): req.requestId
        case .requestVoiceService(let req): req.requestId
        case .search(let req): req.requestId
        }
    }

    func withId(_ id: String) -> ECPRequestMessage {
        switch self {
        case .configureAudio(let val): .configureAudio(val.withId(id))
        case .keyPress(let val): .keyPress(val.withId(id))
        case .launchApp(let val): .launchApp(val.withId(id))
        case .queryActiveApp(let req): .queryActiveApp(req.withId(id))
        case .queryTexteditState(let req): .queryTexteditState(req.withId(id))
        case .setTexteditState(let req): .setTexteditState(req.withId(id))
        case .queryAppIcon(let req): .queryAppIcon(req.withId(id))
        case .queryDeviceApps(let req): .queryDeviceApps(req.withId(id))
        case .queryDeviceInfo(let req): .queryDeviceInfo(req.withId(id))
        case .queryDeviceCapabilities(let req): .queryDeviceCapabilities(req.withId(id))
        case .requestEventsNotify(let req): .requestEventsNotify(req.withId(id))
        case .custom(let req): .custom(req.withId(id))
        case .queryVoiceServiceInfo(let req): .queryVoiceServiceInfo(req.withId(id))
        case .requestVoiceService(let req): .requestVoiceService(req.withId(id))
        case .search(let req): .search(req.withId(id))
        }
    }

    func encode(to encoder: any Encoder) throws {
        switch self {
        case .configureAudio(let value):
            try value.encode(to: encoder)
        case .launchApp(let value):
            try value.encode(to: encoder)
        case .keyPress(let value):
            try value.encode(to: encoder)
        case .queryActiveApp(let value):
            try value.encode(to: encoder)
        case .queryTexteditState(let value):
            try value.encode(to: encoder)
        case .setTexteditState(let value):
            try value.encode(to: encoder)
        case .queryAppIcon(let req):
            try req.encode(to: encoder)
        case .queryDeviceApps(let req):
            try req.encode(to: encoder)
        case .queryDeviceInfo(let req):
            try req.encode(to: encoder)
        case .queryDeviceCapabilities(let req):
            try req.encode(to: encoder)
        case .requestEventsNotify(let req):
            try req.encode(to: encoder)
        case .custom(let req):
            try req.encode(to: encoder)
        case .queryVoiceServiceInfo(let req):
            try req.encode(to: encoder)
        case .requestVoiceService(let req):
            try req.encode(to: encoder)
        case .search(let req):
            try req.encode(to: encoder)
        }
    }

    var debugDescription: String {
        switch self {
        case .configureAudio(let value):
            return "ConfigureAudioRequest (\(value.audioOutput)-\(value.devname ?? "nil"))"
        case .launchApp(let value):
            return "LaunchAppRequest (\(value.channelId))"
        case .keyPress(let value):
            return "KeyPressRequest (\(value.key))"
        case .queryActiveApp:
            return "QueryActiveAppRequest"
        case .queryAppIcon(let value):
            return "QueryAppIconRequest (\(value.channelId))"
        case .queryDeviceApps:
            return "QueryDeviceAppsRequest"
        case .queryDeviceCapabilities:
            return "QueryDeviceCapabilitiesRequest"
        case .queryTexteditState:
            return "QueryTexteditStateRequest"
        case .setTexteditState(let value):
            return "SetTexteditStateRequest (\(value.text)-\(value.texteditId)"
        case .requestEventsNotify(let value):
            return "RequestEventsNotifyRequest (\(value.events))"
        case .queryDeviceInfo:
            return "QueryDeviceInfoRequest"
        case .custom(let value):
            return "CustomRequest (\(value))"
        case .queryVoiceServiceInfo:
            return "QueryVoiceServiceInfo"
        case .requestVoiceService(let req):
            return "VoiceServiceRequest (\(req.sessionId))"
        case .search:
            return "SearchRequest"
        }
    }
}

struct TextEditState: Codable, Equatable, Hashable {
    let masked: String?
    let maxLength: String?
    let texteditId: String
    let selectionEnd: String?
    let selectionStart: String?
    let textEditType: String?
    let text: String?

    static func disconnected() -> Self {
        return TextEditState(
            masked: nil,
            maxLength: nil,
            texteditId: "none",
            selectionEnd: nil,
            selectionStart: nil,
            textEditType: nil,
            text: nil
        )
    }
}

struct ConfigureAudioRequest: Encodable {
    let devname: String?
    let audioOutput: String
    let request: String = "set-audio-output"
    let requestId: String

    func withId(_ id: String) -> Self {
        Self(devname: devname, audioOutput: audioOutput, requestId: id)
    }

    #if !os(watchOS) || !WIDGET
        static func headphonesMode(hostIp: String, requestId: String) -> Self {
            Self(
                devname: "\(hostIp):\(globalHostRTPPort):\(globalRTPPayloadType):\(globalClockRate / 50)",
                audioOutput: "datagram",
                requestId: requestId
            )
        }
    #endif
}

struct AppLaunchRequest: Encodable {
    let request: String = "launch"
    let requestId: String
    let channelId: String
    let params: [String: String]?
    let mode: String?

    init(requestId: String, channelId: String, params: [String: String]? = nil, mode: String? = nil) {
        self.requestId = requestId
        self.channelId = channelId
        self.params = params
        self.mode = mode
    }

    func withId(_ id: String) -> Self {
        Self(requestId: id, channelId: channelId, params: params, mode: mode)
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: Self.CodingKeys.self)
        try container.encode(request, forKey: .request)
        try container.encode(requestId, forKey: .requestId)
        try container.encode(channelId, forKey: .channelId)
        if let mode {
            try container.encode(mode, forKey: .mode)
        }
        if let params {
            let jsonEncoder = JSONEncoder()
            let paramsString = try jsonEncoder.encode(params)

            let paramsStringString = String(data: paramsString, encoding: .utf8)!
            try container.encode(paramsStringString, forKey: .params)
        }
    }

    enum CodingKeys: String, CodingKey {
        case request
        case requestId
        case channelId
        case mode
        case params
    }
}

struct CustomRequest: Codable {
    let request: String
    let requestId: String
    let customParams: [String: String]

    func withId(_ id: String) -> Self {
        Self(request: self.request, requestId: id, customParams: self.customParams)
    }

    init(request: String, requestId: String, customParams: [String: String]) {
        self.request = request
        self.requestId = requestId
        self.customParams = customParams
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: DynamicCodingKey.self)

        request = try container.decode(String.self, forKey: DynamicCodingKey(stringValue: "request")!)
        requestId = (try? container.decode(String.self, forKey: DynamicCodingKey(stringValue: "requestId")!)) ?? ""

        var customParams = [String: String]()
        for key in container.allKeys {
            if key.stringValue != "request" && key.stringValue != "requestId" {
                customParams[key.stringValue] = try container.decode(String.self, forKey: key)
            }
        }

        self.customParams = customParams
    }

    func encode(to encoder: any Encoder) throws {
        var dynamicContainer = encoder.container(keyedBy: DynamicCodingKey.self)
        try dynamicContainer.encode(request, forKey: DynamicCodingKey(stringValue: "request")!)
        try dynamicContainer.encode(requestId, forKey: DynamicCodingKey(stringValue: "requestId")!)

        for (key, value) in customParams {
            try dynamicContainer.encode(value, forKey: DynamicCodingKey(stringValue: key)!)
        }
    }

    private struct DynamicCodingKey: CodingKey {
        var stringValue: String
        var intValue: Int? { nil }

        init?(stringValue: String) {
            self.stringValue = stringValue
        }

        init?(intValue: Int) {
            return nil
        }
    }
}

struct QueryAppIcon: Encodable {
    let request: String = "query-icon"
    let requestId: String
    let channelId: String

    func withId(_ id: String) -> Self {
        Self(requestId: id, channelId: self.channelId)
    }
}
struct QueryApps: Encodable {
    let request: String = "query-apps"
    let requestId: String

    func withId(_ id: String) -> Self {
        Self(requestId: id)
    }
}

struct QueryVoiceServiceInfo: Encodable {
    let request: String = "query-info-for-voice-service"
    let requestId: String

    func withId(_ id: String) -> Self {
        Self(requestId: id)
    }
}

/// `events` is a JSON array encoded as a string, see `VoiceEventBuilder`.
struct VoiceServiceRequest: Encodable {
    let request: String = "send-voice-events"
    let sessionId: String
    let events: String
    let requestId: String

    init(sessionId: String = UUID().uuidString.lowercased(), events: String, requestId: String) {
        self.sessionId = sessionId
        self.events = events
        self.requestId = requestId
    }

    func withId(_ id: String) -> Self {
        Self(sessionId: sessionId, events: events, requestId: id)
    }
}

/// Opens the search screen. The TV answers 400 without `param-command` but
/// accepts any value, and ignores `param-keyword`: the field opens empty and
/// is filled with `set-textedit-text` once `textedit-opened` arrives.
struct SearchRequest: Encodable {
    let request: String = "search"
    let requestId: String
    let command: String
    let keyword: String?

    init(requestId: String, command: String = "browse", keyword: String? = nil) {
        self.requestId = requestId
        self.command = command
        self.keyword = keyword
    }

    func withId(_ id: String) -> Self {
        Self(requestId: id, command: command, keyword: keyword)
    }
}

/// The JSON body of a `query-textedit-state` reply:
/// `{"textedit-state":{"textedit-id":"8","text":"star trek",...}}`, with an
/// id of `none` when no field is open.
struct TexteditStateQueryReply: Decodable {
    struct State: Decodable {
        let texteditId: String
        let text: String?

        enum CodingKeys: String, CodingKey {
            case texteditId = "textedit-id"
            case text
        }
    }

    let texteditState: State

    enum CodingKeys: String, CodingKey {
        case texteditState = "textedit-state"
    }

    var openTexteditId: String? {
        let id = texteditState.texteditId
        return id.isEmpty || id == "none" ? nil : id
    }
}

struct QueryAudioDevice: Encodable {
    let request: String = "query-audio-device"
    let requestId: String

    func withId(_ id: String) -> Self {
        Self(requestId: id)
    }
}

struct QueryDeviceInfo: Encodable {
    let request: String = "query-device-info"
    let requestId: String

    func withId(_ id: String) -> Self {
        Self(requestId: id)
    }
}

struct EventsNotifyRequest: Encodable {
    let request: String = "request-events"
    let requestId: String
    let events: String

    func withId(_ id: String) -> Self {
        Self(requestId: id, events: self.events)
    }
}

struct ActiveAppQueryRequest: Encodable {
    let request: String = "query-active-app"
    let requestId: String

    func withId(_ id: String) -> Self {
        Self(requestId: id)
    }
}

struct TexteditStateQueryRequest: Encodable {
    let request: String = "query-textedit-state"
    let requestId: String

    func withId(_ id: String) -> Self {
        Self(requestId: id)
    }
}

struct KeyPressRequest: Encodable {
    let request: String = "key-press"
    let key: String
    let requestId: String

    func withId(_ id: String) -> Self {
        Self(key: key, requestId: id)
    }
}

struct SetTexteditStateRequest: Encodable {
    let request: String = "set-textedit-text"
    let requestId: String
    let text: String
    let texteditId: String

    func withId(_ id: String) -> Self {
        Self(requestId: id, text: text, texteditId: texteditId)
    }
}

enum ECPResponse: Decodable {
    case base(BaseResponse)

    var responseId: String {
        switch self {
        case .base(let baseResponse):
            return baseResponse.responseId
        }
    }

    var responseType: String {
        switch self {
        case .base(let baseResponse):
            return baseResponse.response
        }
    }

    var status: String {
        switch self {
        case .base(let baseResponse):
            return baseResponse.status
        }
    }

    var isSuccess: Bool {
        switch self {
        case .base(let baseResponse):
            return baseResponse.isSuccess
        }
    }

    init(from decoder: any Decoder) throws {
        let baseResponse = try BaseResponse(from: decoder)
        self = .base(baseResponse)
    }

    var debugDescription: String {
        switch self {
        case .base(let baseResponse):
            return "ECPResponse: \(baseResponse.response)-\(baseResponse.status)"
        }
    }
}

struct BaseResponse: Decodable {
    let response: String
    let responseId: String
    let status: String
    let statusMsg: String?
    let contentData: Data?
    let contentType: String?

    var isSuccess: Bool {
        status == "200"
    }
}
