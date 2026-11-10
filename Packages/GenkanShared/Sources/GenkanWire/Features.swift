import Foundation

// Wire types for the owner features added after v1: coaching the butler, people editing, rules in plain
// words, owner settings (voice, bell, quiet hours, retention, house notes), reply suggestions and statistics.

// MARK: Coaching (「置き配で」「再配達で」「お断り」「伝言を」)

/// A one-tap instruction for the butler while it keeps the floor: the owner steers without taking over.
public enum CoachChip: String, Codable, Sendable, CaseIterable {
    case okihai, redelivery, refuse, message

    public var label: String {
        switch self {
        case .okihai: "置き配で"
        case .redelivery: "再配達で"
        case .refuse: "お断り"
        case .message: "伝言を"
        }
    }

    public var symbol: String {
        switch self {
        case .okihai: "shippingbox"
        case .redelivery: "arrow.uturn.backward.circle"
        case .refuse: "hand.raised"
        case .message: "text.bubble"
        }
    }
}

public struct CoachRequest: Codable, Sendable {
    public var commandId: String
    public var deviceId: DeviceID
    public var chip: CoachChip

    public init(commandId: String = UUID().uuidString, deviceId: DeviceID, chip: CoachChip) {
        self.commandId = commandId
        self.deviceId = deviceId
        self.chip = chip
    }
}

// MARK: Reply suggestions

/// `GET /v1/visits/{id}/suggestions`: short replies the owner can have the butler relay, written for this
/// conversation (Claude) or picked from fixed phrases (offline).
public struct SuggestionsResponse: Codable, Hashable, Sendable {
    public var replies: [String]
    /// "claude" or "offline".
    public var source: String

    public init(replies: [String], source: String) {
        self.replies = replies
        self.source = source
    }
}

// MARK: People

/// `PATCH /v1/people/{id}`: rename, keep forever (pinned), or set the company. Nil fields stay as they are.
public struct PersonEdit: Codable, Sendable {
    public var displayName: String?
    public var company: String?
    public var pinned: Bool?
    /// household, courier or stranger.
    public var kind: String?

    public init(displayName: String? = nil, company: String? = nil, pinned: Bool? = nil, kind: String? = nil) {
        self.displayName = displayName
        self.company = company
        self.pinned = pinned
        self.kind = kind
    }
}

/// `POST /v1/people/{id}/merge`: this person and `other` are the same face; `other` goes.
public struct MergeRequest: Codable, Sendable {
    public var other: String
    public init(other: String) { self.other = other }
}

/// `POST /v1/people` (multipart-free: base64 JPEG): a household member from a photo.
public struct EnrollRequest: Codable, Sendable {
    public var displayName: String
    public var jpegBase64: String

    public init(displayName: String, jpegBase64: String) {
        self.displayName = displayName
        self.jpegBase64 = jpegBase64
    }
}

public struct EnrollResponse: Codable, Sendable {
    public var person: PersonDTO?
    /// Why nothing was learned (no face found, the face is too small …).
    public var error: String?

    public init(person: PersonDTO?, error: String?) {
        self.person = person
        self.error = error
    }
}

// MARK: Rules in plain words

/// `POST /v1/rules/compile`: 「土日は宅配ボックスに置いてもらって」 → a proposed rule set and what changes.
public struct RulesCompileRequest: Codable, Sendable {
    public var text: String
    public init(text: String) { self.text = text }
}

public struct RuleChange: Codable, Hashable, Sendable, Identifiable {
    public var field: String
    public var label: String
    public var before: String
    public var after: String
    public var id: String { field }

    public init(field: String, label: String, before: String, after: String) {
        self.field = field
        self.label = label
        self.before = before
        self.after = after
    }
}

public struct RulesCompileResponse: Codable, Sendable {
    /// The rules with the change applied (not saved yet); nil when nothing could be changed.
    public var proposed: RulesDTO?
    public var settings: OwnerSettingsDTO?
    public var changes: [RuleChange]
    /// One sentence from the butler: what it understood, or why it cannot do it.
    public var note: String
    /// "claude" or "offline".
    public var source: String

    public init(proposed: RulesDTO?, settings: OwnerSettingsDTO?, changes: [RuleChange], note: String, source: String) {
        self.proposed = proposed
        self.settings = settings
        self.changes = changes
        self.note = note
        self.source = source
    }
}

/// Situations the owner can hear the butler handle before a real visitor does (「試しに聞く」).
public enum PreviewSituation: String, Codable, Sendable, CaseIterable, Identifiable {
    case greeting, courier, signature, sales, circular, night, message
    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .greeting: "あいさつ"
        case .courier: "宅配便"
        case .signature: "サインが必要な荷物"
        case .sales: "営業・勧誘"
        case .circular: "回覧板"
        case .night: "夜間"
        case .message: "伝言"
        }
    }
}

public struct RulesPreviewRequest: Codable, Sendable {
    public var situation: PreviewSituation
    /// Use these unsaved rules and settings instead of the ones in force.
    public var rules: RulesDTO?
    public var settings: OwnerSettingsDTO?

    public init(situation: PreviewSituation, rules: RulesDTO? = nil, settings: OwnerSettingsDTO? = nil) {
        self.situation = situation
        self.rules = rules
        self.settings = settings
    }
}

public struct RulesPreviewResponse: Codable, Sendable {
    public var sentences: [String]
    /// 16 kHz mono WAV of the sentences in the butler's voice, base64.
    public var wavBase64: String?

    public init(sentences: [String], wavBase64: String?) {
        self.sentences = sentences
        self.wavBase64 = wavBase64
    }
}

// MARK: Owner settings

/// What rings on the owner's devices when a visitor presses the bell.
public enum BellSound: String, Codable, Sendable, CaseIterable, Identifiable {
    case silent, soft, chime, standard
    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .silent: "無音"
        case .soft: "控えめ"
        case .chime: "チャイム"
        case .standard: "標準の通知音"
        }
    }

    /// File name in the app bundle, or nil for the system sound / no sound.
    public var fileName: String? {
        switch self {
        case .silent: "genkan_silent.caf"
        case .soft: "genkan_soft.caf"
        case .chime: "genkan_chime.caf"
        case .standard: nil
        }
    }
}

/// A voice the home Mac can speak with at the door.
public struct VoiceOption: Codable, Hashable, Sendable, Identifiable {
    public var id: String
    public var name: String
    public var quality: String

    public init(id: String, name: String, quality: String) {
        self.id = id
        self.name = name
        self.quality = quality
    }
}

/// Owner settings kept on the home server (`GET/PUT /v1/settings`).
public struct OwnerSettingsDTO: Codable, Hashable, Sendable {
    /// AVSpeechSynthesisVoice identifier for the butler.
    public var voiceId: String
    /// 0.8 (slow) … 1.2 (brisk) times the standard pace.
    public var speechRate: Double
    public var bellSound: BellSound
    /// 静かな時間帯: rings arrive without sound or banner except emergencies and second presses.
    public var quietHoursEnabled: Bool
    public var quietStartHour: Int
    public var quietEndHour: Int
    /// Visits older than this many days are deleted (0 = keep everything).
    public var retentionDays: Int
    /// Things the butler may tell visitors (「宅配ボックスは門の右側です」). Short sentences, never personal.
    public var houseNotes: [String]
    /// Let Claude write reply suggestions for the owner during a visit.
    public var smartReplies: Bool
    /// AI応対: Claude writes every reply to the visitor (templates only as the fallback).
    public var aiReplies: Bool
    /// "fast" (速さ優先, Claude Haiku 5.5) or "smart" (賢さ優先, Claude Opus 5.5) for replies at the door.
    public var replySpeed: String
    /// Read-only: voices installed on the home Mac.
    public var voices: [VoiceOption]

    public init(voiceId: String = "com.apple.voice.enhanced.ja-JP.Kyoko", speechRate: Double = 1.0, bellSound: BellSound = .standard,
                quietHoursEnabled: Bool = false, quietStartHour: Int = 22, quietEndHour: Int = 7, retentionDays: Int = 0,
                houseNotes: [String] = [], smartReplies: Bool = true, aiReplies: Bool = true, voices: [VoiceOption] = []) {
        self.aiReplies = aiReplies
        self.replySpeed = "fast"
        self.voiceId = voiceId
        self.speechRate = speechRate
        self.bellSound = bellSound
        self.quietHoursEnabled = quietHoursEnabled
        self.quietStartHour = quietStartHour
        self.quietEndHour = quietEndHour
        self.retentionDays = retentionDays
        self.houseNotes = houseNotes
        self.smartReplies = smartReplies
        self.voices = voices
    }

    public init(from decoder: Decoder) throws {
        // Every field is optional on the wire so older servers and apps keep decoding.
        let d = OwnerSettingsDTO()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        voiceId = try c.decodeIfPresent(String.self, forKey: .voiceId) ?? d.voiceId
        speechRate = try c.decodeIfPresent(Double.self, forKey: .speechRate) ?? d.speechRate
        bellSound = try c.decodeIfPresent(BellSound.self, forKey: .bellSound) ?? d.bellSound
        quietHoursEnabled = try c.decodeIfPresent(Bool.self, forKey: .quietHoursEnabled) ?? d.quietHoursEnabled
        quietStartHour = try c.decodeIfPresent(Int.self, forKey: .quietStartHour) ?? d.quietStartHour
        quietEndHour = try c.decodeIfPresent(Int.self, forKey: .quietEndHour) ?? d.quietEndHour
        retentionDays = try c.decodeIfPresent(Int.self, forKey: .retentionDays) ?? d.retentionDays
        houseNotes = try c.decodeIfPresent([String].self, forKey: .houseNotes) ?? d.houseNotes
        smartReplies = try c.decodeIfPresent(Bool.self, forKey: .smartReplies) ?? d.smartReplies
        aiReplies = try c.decodeIfPresent(Bool.self, forKey: .aiReplies) ?? d.aiReplies
        replySpeed = try c.decodeIfPresent(String.self, forKey: .replySpeed) ?? d.replySpeed
        voices = try c.decodeIfPresent([VoiceOption].self, forKey: .voices) ?? d.voices
    }

    /// Is `date` inside the quiet hours (JST)?
    public func isQuiet(_ date: Date, calendar: Calendar) -> Bool {
        guard quietHoursEnabled, quietStartHour != quietEndHour else { return false }
        let h = calendar.component(.hour, from: date)
        return quietStartHour > quietEndHour ? (h >= quietStartHour || h < quietEndHour) : (h >= quietStartHour && h < quietEndHour)
    }

    public static let retentionChoices = [0, 30, 90, 180, 365]
}

// MARK: Statistics

public struct StatsDTO: Codable, Hashable, Sendable {
    public struct Count: Codable, Hashable, Sendable, Identifiable {
        public var key: String
        public var label: String
        public var count: Int
        public var id: String { key }

        public init(key: String, label: String, count: Int) {
            self.key = key
            self.label = label
            self.count = count
        }
    }

    public var days: Int
    public var total: Int
    /// One entry per day, oldest first, keyed `yyyy-MM-dd`.
    public var perDay: [Count]
    /// 24 entries, keyed "0" … "23".
    public var perHour: [Count]
    public var byRole: [Count]
    public var byOutcome: [Count]
    /// Share of visits the butler finished without the owner (0 … 1).
    public var handledByButler: Double
    public var parcels: Int
    /// Median seconds from the press to the end of the visit.
    public var medianSeconds: Double?
    public var busiestHour: Int?

    public init(days: Int, total: Int, perDay: [Count], perHour: [Count], byRole: [Count], byOutcome: [Count],
                handledByButler: Double, parcels: Int, medianSeconds: Double?, busiestHour: Int?) {
        self.days = days
        self.total = total
        self.perDay = perDay
        self.perHour = perHour
        self.byRole = byRole
        self.byOutcome = byOutcome
        self.handledByButler = handledByButler
        self.parcels = parcels
        self.medianSeconds = medianSeconds
        self.busiestHour = busiestHour
    }
}

extension VisitorRole {
    /// Owner-facing name of the role.
    public var label: String {
        switch self {
        case .courier: "配達"
        case .postal: "郵便"
        case .sales: "営業・勧誘"
        case .neighbor: "ご近所"
        case .household: "家族"
        case .police: "警察"
        case .utility: "点検・工事"
        case .survey: "調査"
        case .stranger: "その他"
        case .unknown: "不明"
        }
    }
}

// MARK: The door without a visitor

/// `POST /v1/door/say`: the butler says the owner's words at the door (「家の者から、『…』とのことです。」).
public struct DoorSayRequest: Codable, Sendable {
    public var commandId: String
    public var deviceId: DeviceID
    public var text: String

    public init(commandId: String = UUID().uuidString, deviceId: DeviceID, text: String) {
        self.commandId = commandId
        self.deviceId = deviceId
        self.text = text
    }
}

// MARK: Talking with the butler in the app

public struct ChatMessage: Codable, Hashable, Sendable, Identifiable {
    public enum Role: String, Codable, Sendable { case owner, butler }
    public var id: UUID
    public var role: Role
    public var text: String
    /// Visits the butler pointed at in this answer.
    public var visitIds: [VisitID]
    /// A change to the house rules the butler suggests (sent to `/v1/rules/compile` when the owner taps it).
    public var ruleRequest: String?

    public init(id: UUID = UUID(), role: Role, text: String, visitIds: [VisitID] = [], ruleRequest: String? = nil) {
        self.id = id
        self.role = role
        self.text = text
        self.visitIds = visitIds
        self.ruleRequest = ruleRequest
    }
}

/// `POST /v1/butler/chat`: the conversation so far (the server keeps none of it).
public struct ChatRequest: Codable, Sendable {
    public var messages: [ChatMessage]
    public init(messages: [ChatMessage]) { self.messages = messages }
}

public struct ChatResponse: Codable, Sendable {
    public var message: ChatMessage
    public var cards: [VisitCard]
    /// "claude" or "offline".
    public var source: String

    public init(message: ChatMessage, cards: [VisitCard], source: String) {
        self.message = message
        self.cards = cards
        self.source = source
    }
}
