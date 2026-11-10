import Foundation

// Request and response bodies of the owner API (design §10, revised in §0.8).

public struct CommandRequest: Codable, Sendable {
    public var commandId: String
    public var deviceId: DeviceID
    public var force: Bool?

    public init(commandId: String = UUID().uuidString, deviceId: DeviceID, force: Bool? = nil) {
        self.commandId = commandId
        self.deviceId = deviceId
        self.force = force
    }
}

public enum CommandResult: String, Codable, Sendable {
    case granted, floorBusy, alreadyOwner, noVisit, accepted, rejected
}

public struct CommandResponse: Codable, Sendable {
    public var result: CommandResult
    public var visitId: VisitID?
    public var floorDevice: DeviceID?
    public var at: Date

    public init(result: CommandResult, visitId: VisitID?, floorDevice: DeviceID?, at: Date) {
        self.result = result
        self.visitId = visitId
        self.floorDevice = floorDevice
        self.at = at
    }
}

/// Owner relay through the butler's voice, always attributed (「家の者から…」).
public struct SayRequest: Codable, Sendable {
    public enum Kind: String, Codable, Sendable { case quick, dictation }
    public var commandId: String
    public var deviceId: DeviceID
    public var kind: Kind
    public var phraseId: QuickPhrase?
    public var text: String?

    public init(commandId: String = UUID().uuidString, deviceId: DeviceID, kind: Kind,
                phraseId: QuickPhrase? = nil, text: String? = nil) {
        self.commandId = commandId
        self.deviceId = deviceId
        self.kind = kind
        self.phraseId = phraseId
        self.text = text
    }
}

public enum QuickPhrase: String, Codable, Sendable, CaseIterable {
    case comingNow, leaveAtDoor, pleaseWait, noThanks

    /// Phrase spoken inside 「家の者から、『…』とのことです。」
    public var phrase: String {
        switch self {
        case .comingNow: "すぐ参ります"
        case .leaveAtDoor: "玄関前に置いてください"
        case .pleaseWait: "少々お待ちください"
        case .noThanks: "結構です"
        }
    }

    /// Button label in the apps.
    public var label: String {
        switch self {
        case .comingNow: "今行きます"
        case .leaveAtDoor: "置き配で"
        case .pleaseWait: "少々お待ちを"
        case .noThanks: "結構です"
        }
    }
}

public struct PTTRequest: Codable, Sendable {
    public enum State: String, Codable, Sendable { case start, end }
    public var commandId: String
    public var deviceId: DeviceID
    public var state: State

    public init(commandId: String = UUID().uuidString, deviceId: DeviceID, state: State) {
        self.commandId = commandId
        self.deviceId = deviceId
        self.state = state
    }
}

/// Sent by an owner device once it has rendered the floor grant (「どうぞ」); starts the bridge timer.
public struct RenderedAck: Codable, Sendable {
    public var commandId: String
    public var deviceId: DeviceID

    public init(commandId: String, deviceId: DeviceID) {
        self.commandId = commandId
        self.deviceId = deviceId
    }
}

public struct SearchRequest: Codable, Sendable {
    public var q: String
    public var offline: Bool?

    public init(q: String, offline: Bool? = nil) {
        self.q = q
        self.offline = offline
    }
}

public struct VisitCard: Codable, Hashable, Sendable, Identifiable {
    public var visitId: VisitID
    public var at: Date
    public var quietLine: String
    public var role: VisitorRole
    public var outcome: VisitOutcome?
    public var snippet: String?
    public var hasThumb: Bool
    public var id: VisitID { visitId }

    public init(visitId: VisitID, at: Date, quietLine: String, role: VisitorRole, outcome: VisitOutcome?,
                snippet: String?, hasThumb: Bool) {
        self.visitId = visitId
        self.at = at
        self.quietLine = quietLine
        self.role = role
        self.outcome = outcome
        self.snippet = snippet
        self.hasThumb = hasThumb
    }
}

public struct SearchResponse: Codable, Sendable {
    public enum Source: String, Codable, Sendable { case claude, offline }
    public var answer: String?
    public var cards: [VisitCard]
    public var source: Source
    public var window: String?

    public init(answer: String?, cards: [VisitCard], source: Source, window: String? = nil) {
        self.answer = answer
        self.cards = cards
        self.source = source
        self.window = window
    }
}

public struct VisitEventsResponse: Codable, Sendable {
    public var visit: VisitDTO?
    public var utterances: [UtteranceDTO]
    public var lastSeq: Int

    public init(visit: VisitDTO?, utterances: [UtteranceDTO], lastSeq: Int) {
        self.visit = visit
        self.utterances = utterances
        self.lastSeq = lastSeq
    }
}

/// `POST /v1/push`: an APNs token from an owner device (hex). `device` is the app's remote-notification
/// token, `liveActivityStart` its push-to-start token, `liveActivity` one activity's update token.
public struct PushRegistration: Codable, Hashable, Sendable {
    public enum Kind: String, Codable, Sendable { case device, liveActivityStart, liveActivity }
    public var kind: Kind
    public var token: String
    public var visitId: VisitID?

    public init(kind: Kind, token: String, visitId: VisitID? = nil) {
        self.kind = kind
        self.token = token
        self.visitId = visitId
    }
}

/// `POST /v1/push` reply: whether genkand will start this device's Live Activities by push. When true the app
/// stops starting them from the event stream itself, so a ring never shows two activities.
public struct PushRegistrationResponse: Codable, Hashable, Sendable {
    /// The server has an APNs key: rings and the away digest arrive by push.
    public var enabled: Bool
    public var startsByPush: Bool

    public init(enabled: Bool, startsByPush: Bool) {
        self.enabled = enabled
        self.startsByPush = startsByPush
    }
}

/// Live Activity loopback instruction (design §9.4, transport `loopback`).
public struct LAEvent: Codable, Hashable, Sendable {
    public enum Kind: String, Codable, Sendable { case start, update, end }
    public var kind: Kind
    public var visitId: VisitID
    public var startedAt: Date
    public var state: VisitContentState
    public var alertTitle: String?
    public var alertBody: String?
    public var staleDate: Date?
    public var dismissalDate: Date?
    public var timestamp: Date
    /// Alert sound: nil = the system sound, "none" = silent (quiet hours), else a sound file in the app bundle.
    public var sound: String?

    /// The `sound` value for an APNs payload (nil = leave it out).
    public var apnsSound: String? { sound == nil ? "default" : (sound == "none" ? nil : sound) }

    public init(kind: Kind, visitId: VisitID, startedAt: Date, state: VisitContentState, alertTitle: String? = nil,
                alertBody: String? = nil, staleDate: Date? = nil, dismissalDate: Date? = nil, timestamp: Date) {
        self.kind = kind
        self.visitId = visitId
        self.startedAt = startedAt
        self.state = state
        self.alertTitle = alertTitle
        self.alertBody = alertBody
        self.staleDate = staleDate
        self.dismissalDate = dismissalDate
        self.timestamp = timestamp
    }
}

/// Messages on the realtime event stream (`GET /v1/events`, Server-Sent Events).
public enum LinkEvent: Sendable, Equatable {
    case hello(StatusDTO)
    case visit(VisitDTO)
    case utterance(UtteranceDTO)
    case floor(visitId: VisitID, device: DeviceID?)
    case liveActivity(LAEvent)
    case health(StatusDTO)
    /// 「お出かけ中の来客」: written when the owner comes home (or at 21:30 if still out).
    case summary(AwaySummaryDTO)

    public var name: String {
        switch self {
        case .hello: "hello"
        case .visit: "visit"
        case .utterance: "utterance"
        case .floor: "floor"
        case .liveActivity: "la"
        case .health: "health"
        case .summary: "summary"
        }
    }
}

extension LinkEvent: Codable {
    private enum CodingKeys: String, CodingKey { case type, status, visit, utterance, visitId, device, la, summary }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(String.self, forKey: .type) {
        case "hello": self = .hello(try c.decode(StatusDTO.self, forKey: .status))
        case "health": self = .health(try c.decode(StatusDTO.self, forKey: .status))
        case "visit": self = .visit(try c.decode(VisitDTO.self, forKey: .visit))
        case "utterance": self = .utterance(try c.decode(UtteranceDTO.self, forKey: .utterance))
        case "floor": self = .floor(visitId: try c.decode(String.self, forKey: .visitId),
                                    device: try c.decodeIfPresent(String.self, forKey: .device))
        case "la": self = .liveActivity(try c.decode(LAEvent.self, forKey: .la))
        case "summary": self = .summary(try c.decode(AwaySummaryDTO.self, forKey: .summary))
        case let other:
            throw DecodingError.dataCorruptedError(forKey: .type, in: c, debugDescription: "unknown event \(other)")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(name, forKey: .type)
        switch self {
        case .hello(let s), .health(let s): try c.encode(s, forKey: .status)
        case .visit(let v): try c.encode(v, forKey: .visit)
        case .utterance(let u): try c.encode(u, forKey: .utterance)
        case .floor(let id, let d):
            try c.encode(id, forKey: .visitId)
            try c.encodeIfPresent(d, forKey: .device)
        case .liveActivity(let e): try c.encode(e, forKey: .la)
        case .summary(let a): try c.encode(a, forKey: .summary)
        }
    }
}

/// JSON coding used on the owner API (ISO 8601 dates with fractional seconds).
public enum WireJSON {
    public static func encoder() -> JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .custom { date, enc in
            var c = enc.singleValueContainer()
            try c.encode(date.timeIntervalSince1970)
        }
        e.outputFormatting = [.withoutEscapingSlashes]
        return e
    }

    public static func decoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .custom { dec in
            let c = try dec.singleValueContainer()
            return Date(timeIntervalSince1970: try c.decode(Double.self))
        }
        return d
    }
}

/// A face the house remembers (「人」 screen). Crops are served separately and never leave the home network.
public struct PersonDTO: Codable, Hashable, Sendable, Identifiable {
    public var id: String
    /// household, courier or stranger.
    public var kind: String
    public var displayName: String
    public var company: String?
    public var visits: Int
    public var lastSeen: Date?
    public var expiresAt: Date?
    public var samples: Int
    /// Kept forever (never expires).
    public var pinned: Bool?

    public init(id: String, kind: String, displayName: String, company: String?, visits: Int, lastSeen: Date?, expiresAt: Date?, samples: Int,
                pinned: Bool? = nil) {
        self.pinned = pinned
        self.id = id
        self.kind = kind
        self.displayName = displayName
        self.company = company
        self.visits = visits
        self.lastSeen = lastSeen
        self.expiresAt = expiresAt
        self.samples = samples
    }
}

/// `POST /v1/visits/{id}/identity`: the owner says who was at the door.
public struct IdentifyRequest: Codable, Sendable {
    public var personId: String
    public init(personId: String) { self.personId = personId }
}

/// Who came while the owner was out (design §0.8.8). Times, companies and outcomes come from the records;
/// only the opening sentence and the short notes may be written by Claude.
public struct AwaySummaryDTO: Codable, Hashable, Sendable {
    public var day: String
    public var from: Date
    public var to: Date
    public var text: String
    public var visitIds: [VisitID]
    /// Things the owner may want to do (再配達, 伝言, 荷物の取り込み).
    public var actions: [String]
    /// "claude" or "template".
    public var source: String

    public init(day: String, from: Date, to: Date, text: String, visitIds: [VisitID], actions: [String], source: String) {
        self.day = day
        self.from = from
        self.to = to
        self.text = text
        self.visitIds = visitIds
        self.actions = actions
        self.source = source
    }
}

/// The butler's house rules as the owner edits them (`GET/PUT /v1/rules`, design §7.1). Fixed rules are
/// listed read-only; the rest are fields. Places are short Japanese nouns the butler says aloud.
public struct RulesDTO: Codable, Hashable, Sendable {
    public var okihaiPlace: String
    public var exclusionWaitSeconds: Int
    public var refuseSales: Bool
    public var allowFlyers: Bool
    public var circularPlace: String
    public var nightStartHour: Int
    public var nightEndHour: Int
    public var recordNoPress: Bool
    public var version: Int
    /// Read-only: the promises the butler always keeps.
    public var fixed: [String]
    /// Read-only: how the butler will say it with these settings.
    public var preview: [String]

    public init(okihaiPlace: String, exclusionWaitSeconds: Int, refuseSales: Bool, allowFlyers: Bool, circularPlace: String,
                nightStartHour: Int, nightEndHour: Int, recordNoPress: Bool, version: Int, fixed: [String] = [], preview: [String] = []) {
        self.okihaiPlace = okihaiPlace
        self.exclusionWaitSeconds = exclusionWaitSeconds
        self.refuseSales = refuseSales
        self.allowFlyers = allowFlyers
        self.circularPlace = circularPlace
        self.nightStartHour = nightStartHour
        self.nightEndHour = nightEndHour
        self.recordNoPress = recordNoPress
        self.version = version
        self.fixed = fixed
        self.preview = preview
    }
}

/// `POST /v1/pair` (no bearer token): trade the household's pairing password for this device's own token.
public struct PairRequest: Codable, Sendable {
    public var password: String
    /// Shown to the owner in the paired-device list (e.g. the iPhone's name).
    public var name: String
    /// `iphone` or `watch`.
    public var kind: String

    public init(password: String, name: String, kind: String) {
        self.password = password
        self.name = name
        self.kind = kind
    }
}

public struct PairResponse: Codable, Sendable {
    public var token: String
    public var deviceId: String

    public init(token: String, deviceId: String) {
        self.token = token
        self.deviceId = deviceId
    }
}
