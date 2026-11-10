import Foundation

// Wire model shared by genkand, the iOS app, its widget extension and the Watch app.
// Everything here is plain Codable data; no platform frameworks.

public typealias VisitID = String
public typealias DeviceID = String

/// Phase of a visit as the owner sees it (Live Activity, app, Watch).
public enum VisitPhase: String, Codable, Sendable, CaseIterable {
    case ringing, conversing, needsOwner, ownerTalking, done
}

/// What the butler is doing right now; drives the trailing glyph of the Dynamic Island.
public enum VisitActivity: String, Codable, Sendable {
    case speaking, listening, thinking, owner, idle
}

/// Conditions that make the moment less reliable; always shown honestly to the owner.
public enum DegradedFlag: String, Codable, Sendable, CaseIterable {
    case polling, voiceOff, brainOffline, privacyMode, otherTalker, simulated, wanDown
}

/// Coarse role of the visitor, derived from evidence (never from appearance alone).
public enum VisitorRole: String, Codable, Sendable, CaseIterable {
    case courier, postal, sales, neighbor, household, police, utility, survey, stranger, unknown

    /// SF Symbol used on every owner surface.
    public var symbol: String {
        switch self {
        case .courier: "shippingbox.fill"
        case .postal: "envelope.fill"
        case .sales: "briefcase.fill"
        case .household: "house.fill"
        case .neighbor: "person.2.fill"
        case .police: "shield.lefthalf.filled"
        case .utility: "wrench.and.screwdriver.fill"
        case .survey, .stranger, .unknown: "person.fill"
        }
    }
}

/// How a visit ended. The owner-facing phrase is fixed text, never written by the model.
public enum VisitOutcome: String, Codable, Sendable, CaseIterable {
    case okihai, fuzaihyo, refusedSales, messageTaken, circularAccepted, householdHome
    case ownerHandled, leftBeforeAnswer, leftDuringConversation, leftSilent
    case emergencyNotified, policeMessage, parcelNoPress, interrupted, noMessage
    /// The owner called out at the door from the app (no bell).
    case ownerCalled
    /// The butler said the owner's words at the door with nobody ringing.
    case announced

    public var phrase: String {
        switch self {
        case .okihai: "置き配で対応済み"
        case .fuzaihyo: "不在票をお願いしました"
        case .refusedSales: "お断りしました"
        case .messageTaken: "伝言を預かりました"
        case .circularAccepted: "回覧板を受け取りました"
        case .householdHome: "帰宅"
        case .ownerHandled: "あなたが対応"
        // The door only knows nobody answered or the talk stopped, not that the visitor left.
        case .leftBeforeAnswer: "応答がないまま終了しました"
        case .leftDuringConversation: "会話の途中で終了しました"
        case .leftSilent: "お話しがないまま終了しました"
        case .emergencyNotified: "119番・110番を案内し、通知しました"
        case .policeMessage: "用件を預かりました"
        case .parcelNoPress: "荷物が置かれました（呼び出しなし）"
        case .interrupted: "システム中断"
        case .noMessage: "伝言なしで帰られました"
        case .ownerCalled: "あなたが玄関で話しました"
        case .announced: "執事が玄関で伝えました"
        }
    }
}

/// Live Activity content state. The server encodes this with a default JSONEncoder
/// (dates as seconds since 2001) so APNs payloads decode in ActivityKit (research H3).
public struct VisitContentState: Codable, Hashable, Sendable {
    public var seq: Int
    public var phase: VisitPhase
    public var headline: String
    public var line: String
    public var roleSymbol: String
    public var activity: VisitActivity
    public var canTakeOver: Bool
    public var degraded: [DegradedFlag]
    public var endedAt: Date?
    public var outcome: VisitOutcome?

    public init(seq: Int, phase: VisitPhase, headline: String, line: String, roleSymbol: String,
                activity: VisitActivity, canTakeOver: Bool, degraded: [DegradedFlag] = [],
                endedAt: Date? = nil, outcome: VisitOutcome? = nil) {
        self.seq = seq
        self.phase = phase
        self.headline = headline
        self.line = line
        self.roleSymbol = roleSymbol
        self.activity = activity
        self.canTakeOver = canTakeOver
        self.degraded = degraded
        self.endedAt = endedAt
        self.outcome = outcome
    }

    /// The quiet line, e.g. 「配達員・ヤマト — 置き配で対応済み」.
    public var quietLine: String { "\(headline) — \(line)" }
}

public enum Speaker: String, Codable, Sendable {
    case visitor, butler, owner, system
}

/// One line of the visit transcript.
public struct UtteranceDTO: Codable, Hashable, Sendable, Identifiable {
    public var id: Int
    public var visitId: VisitID
    public var speaker: Speaker
    public var text: String
    public var at: Date
    /// For a butler sentence cut by a takeover: number of characters the visitor heard.
    public var cutAtChar: Int?
    /// For owner speech: when the door finished playing it.
    public var deliveredAt: Date?
    public var isFinal: Bool

    public init(id: Int, visitId: VisitID, speaker: Speaker, text: String, at: Date,
                cutAtChar: Int? = nil, deliveredAt: Date? = nil, isFinal: Bool = true) {
        self.id = id
        self.visitId = visitId
        self.speaker = speaker
        self.text = text
        self.at = at
        self.cutAtChar = cutAtChar
        self.deliveredAt = deliveredAt
        self.isFinal = isFinal
    }
}

/// Who holds the talk floor at the door.
public enum Floor: Codable, Hashable, Sendable {
    case butler
    case owner(DeviceID)

    public var ownerDevice: DeviceID? {
        if case .owner(let d) = self { return d }
        return nil
    }
}

/// A visit as owner devices see it.
public struct VisitDTO: Codable, Hashable, Sendable, Identifiable {
    public var id: VisitID
    public var pressedAt: Date?
    public var endedAt: Date?
    public var role: VisitorRole
    public var company: String?
    public var purpose: String?
    public var headline: String
    public var line: String
    public var phase: VisitPhase
    public var outcome: VisitOutcome?
    public var ownerJoined: Bool
    public var summary: String?
    public var identityLabel: String?
    public var simulated: Bool
    public var floorDevice: DeviceID?
    public var degraded: [DegradedFlag]
    public var utterances: [UtteranceDTO]?
    /// A parcel was seen in the door area after the visitor left.
    public var parcelLeft: Bool?
    /// The message the visitor left, verbatim (shown quoted with attribution).
    public var message: String?
    /// A recording of the visit is on the home server (`/v1/visits/{id}/clip.mp4`).
    public var hasClip: Bool?

    public init(id: VisitID, pressedAt: Date?, endedAt: Date? = nil, role: VisitorRole, company: String? = nil,
                purpose: String? = nil, headline: String, line: String, phase: VisitPhase,
                outcome: VisitOutcome? = nil, ownerJoined: Bool = false, summary: String? = nil,
                identityLabel: String? = nil, simulated: Bool, floorDevice: DeviceID? = nil,
                degraded: [DegradedFlag] = [], utterances: [UtteranceDTO]? = nil, parcelLeft: Bool? = nil) {
        self.parcelLeft = parcelLeft
        self.id = id
        self.pressedAt = pressedAt
        self.endedAt = endedAt
        self.role = role
        self.company = company
        self.purpose = purpose
        self.headline = headline
        self.line = line
        self.phase = phase
        self.outcome = outcome
        self.ownerJoined = ownerJoined
        self.summary = summary
        self.identityLabel = identityLabel
        self.simulated = simulated
        self.floorDevice = floorDevice
        self.degraded = degraded
        self.utterances = utterances
    }

    public var quietLine: String {
        "\(headline) — \(line)" + (ownerJoined && outcome != .ownerHandled ? "（途中からあなた）" : "")
    }
}

/// Server status for the 「玄関」 tab and the Watch.
public struct StatusDTO: Codable, Hashable, Sendable {
    public var serverTime: Date
    public var simulated: Bool
    public var provider: String
    public var degraded: [DegradedFlag]
    public var currentVisitId: VisitID?
    public var version: String

    public init(serverTime: Date, simulated: Bool, provider: String, degraded: [DegradedFlag],
                currentVisitId: VisitID?, version: String) {
        self.serverTime = serverTime
        self.simulated = simulated
        self.provider = provider
        self.degraded = degraded
        self.currentVisitId = currentVisitId
        self.version = version
    }
}
