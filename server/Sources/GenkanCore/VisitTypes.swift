import Foundation
import GenkanWire

// Inputs and effects of the visit reducer (design §5.1). Every nondeterministic fact arrives as a
// stamped input; every action leaves as an effect. Both are written to the event log.

public enum VisitInput: Codable, Sendable, Equatable {
    case press(on: Bool)
    case person(on: Bool)
    case speech(SpeechFact)
    case talk(TalkFact)
    case brain(BrainResult)
    case owner(OwnerCommand)
    case timer(TimerID)
    case degraded([DegradedFlag])
    /// Who perception thinks this is (design §6.3). Owner-facing only: never spoken at the door.
    case identity(IdentityFact)
    /// Something was left in the door area after the visitor walked away (design §6.5).
    case parcel(left: Bool)
}

public enum IdentityKind: String, Codable, Sendable, CaseIterable {
    case household, courier, stranger
}

public enum IdentityDecision: String, Codable, Sendable {
    /// Scored above `known` on enough frames.
    case known
    /// Between `likely` and `known`: shown hedged (「らしき方」).
    case likely
    /// A face we have no record of.
    case new
}

/// What perception tells the reducer about the visitor's face. Text and numbers only; embeddings and
/// crops stay in GenkanPerception.
public struct IdentityFact: Codable, Sendable, Equatable {
    public var identityId: String?
    public var kind: IdentityKind?
    /// Household display name (「母」) or a courier label (「ヤマトの配達員A」).
    public var displayName: String?
    public var company: String?
    public var decision: IdentityDecision
    public var score: Double
    public var frames: Int
    /// When this face was last at the door before this visit, and how many visits it has made.
    public var lastSeen: Date?
    public var priorVisits: Int

    public init(identityId: String?, kind: IdentityKind?, displayName: String?, company: String? = nil,
                decision: IdentityDecision, score: Double, frames: Int, lastSeen: Date? = nil, priorVisits: Int = 0) {
        self.identityId = identityId
        self.kind = kind
        self.displayName = displayName
        self.company = company
        self.decision = decision
        self.score = score
        self.frames = frames
        self.lastSeen = lastSeen
        self.priorVisits = priorVisits
    }
}

public enum SpeechFact: Codable, Sendable, Equatable {
    /// Visitor voice (outside echo windows) for at least 300 ms.
    case voiceStart
    case voiceEnd
    case volatile(String)
    case final(text: String, confidence: Double)
    /// The owner's push-to-talk speech, transcribed locally.
    case ownerFinal(text: String)
}

public enum TalkFact: Codable, Sendable, Equatable {
    case opened
    case failed(String)
    case busy
    case sentenceStarted(String)
    case sentenceFinished(String)
    case cut(sentenceId: String, heardChars: Int)
    case ready
    case ownerAudioPlayed(String)
    case closed
}

public enum ButlerAction: String, Codable, Sendable, CaseIterable {
    case requestOkihai = "request_okihai", requestSignatureWait = "request_signature_wait"
    case requestFuzaihyo = "request_fuzaihyo", askCompany = "ask_company", refuseSales = "refuse_sales"
    case acceptCircular = "accept_circular", takeMessage = "take_message", closeThanks = "close_thanks"
    case answerNone = "answer_none", emergencyGuidance = "emergency_guidance", escalate = "escalate"
    case freeReply = "free_reply"
}

/// Facts extracted from the conversation (text only).
public struct VisitFacts: Codable, Sendable, Equatable, Hashable {
    public var company: String?
    public var purpose: String?
    public var visitorName: String?
    public var messageForOwner: String?

    public init(company: String? = nil, purpose: String? = nil, visitorName: String? = nil, messageForOwner: String? = nil) {
        self.company = company
        self.purpose = purpose
        self.visitorName = visitorName
        self.messageForOwner = messageForOwner
    }
}

/// A turn decided by Claude (the `door_turn` tool), already validated by the brain.
public struct Decision: Codable, Sendable, Equatable {
    public var intent: VisitorIntent
    public var action: ButlerAction
    public var say: [String]
    public var facts: VisitFacts

    public init(intent: VisitorIntent, action: ButlerAction, say: [String], facts: VisitFacts) {
        self.intent = intent
        self.action = action
        self.say = say
        self.facts = facts
    }
}

public enum BrainResult: Codable, Sendable, Equatable {
    case decision(turn: Int, Decision)
    case miss(turn: Int, reason: String)
    case facts(turn: Int, VisitFacts)
    /// Claude's first sentence for this turn, streamed and validated before the whole decision has arrived.
    case early(turn: Int, sentence: String)
}

public enum OwnerCommand: Codable, Sendable, Equatable {
    case takeover(commandId: String, device: DeviceID, force: Bool)
    case handback(commandId: String, device: DeviceID)
    case rendered(commandId: String, device: DeviceID)
    case pttStart(device: DeviceID)
    case pttEnd(device: DeviceID)
    case quick(commandId: String, device: DeviceID, phrase: QuickPhrase)
    case dictation(commandId: String, device: DeviceID, text: String)
    case atDoor(commandId: String, device: DeviceID)
    case end(commandId: String)
    /// A one-tap instruction for the butler while it keeps the floor (「置き配で」「再配達で」「お断り」「伝言を」).
    case coach(commandId: String, device: DeviceID, chip: CoachChip)
    /// 「玄関で話す」 with nobody ringing: the owner opens the door speaker (a takeover if a visit is on).
    case openDoor(commandId: String, device: DeviceID)
    /// 「執事に言わせる」: the butler says the owner's words at the door (a relay if a visit is on).
    case announce(commandId: String, device: DeviceID, text: String)
}

public enum TimerID: String, Codable, Sendable, CaseIterable {
    case silencePrompt, silenceClose, decisionDeadline, filler, exclusionWait, bridge, bridgeCap
    case ownerSilence, ownerCap, conversationCap, visitHardCap, visitorGone, endHold, emergencyRealert
}

public enum Lane: String, Codable, Sendable { case butler, relay, cue }

/// One sentence for the talk arbiter. Sentences are the unit of pacing and of the takeover cut.
public struct Sentence: Codable, Sendable, Equatable {
    public var id: String
    public var text: String
    public var template: TemplateID?
    public var lane: Lane
    /// Dropped (not cut) if the visitor starts talking before it begins (the invitation).
    public var skippable: Bool

    public init(id: String, text: String, template: TemplateID? = nil, lane: Lane = .butler, skippable: Bool = false) {
        self.id = id
        self.text = text
        self.template = template
        self.lane = lane
        self.skippable = skippable
    }
}

public enum DropMode: String, Codable, Sendable {
    /// Drop queued skippable sentences only (the invitation).
    case skippable
    /// Barge-in: drop queued sentences and stop sending the current one; no TalkReset.
    case bargeIn
    /// Takeover: drop everything; the arbiter also resets the device buffer.
    case all
}

public enum EscalationKind: String, Codable, Sendable {
    case parcelExclusion, okihaiDeclined, pressAgain, residentTwice, unresolved, householdDoor, emergency, police
}

public enum LAKind: String, Codable, Sendable { case start, update, end }

public struct LAUpdate: Codable, Sendable, Equatable {
    public var kind: LAKind
    public var visitId: VisitID
    public var startedAt: Date
    public var state: VisitContentState
    public var alert: Bool

    public init(kind: LAKind, visitId: VisitID, startedAt: Date, state: VisitContentState, alert: Bool) {
        self.kind = kind
        self.visitId = visitId
        self.startedAt = startedAt
        self.state = state
        self.alert = alert
    }
}

public enum NoticeLevel: String, Codable, Sendable { case passive, active, timeSensitive }

public struct OwnerNotice: Codable, Sendable, Equatable {
    public var visitId: VisitID
    public var level: NoticeLevel
    public var title: String
    public var body: String

    public init(visitId: VisitID, level: NoticeLevel, title: String, body: String) {
        self.visitId = visitId
        self.level = level
        self.title = title
        self.body = body
    }
}

/// What Claude is asked to decide for one turn (text only).
public struct TurnRequest: Codable, Sendable, Equatable {
    public var visitId: VisitID
    public var turn: Int
    public var shadow: Bool
    public var transcript: [TranscriptLine]
    public var facts: VisitFacts
    public var role: VisitorRole
    public var flags: [ParcelFlag]
    public var hint: VisitorIntent
    public var allowedActions: [ButlerAction]
    public var timeBucket: String

    public init(visitId: VisitID, turn: Int, shadow: Bool, transcript: [TranscriptLine], facts: VisitFacts, role: VisitorRole,
                flags: [ParcelFlag], hint: VisitorIntent, allowedActions: [ButlerAction], timeBucket: String) {
        self.visitId = visitId
        self.turn = turn
        self.shadow = shadow
        self.transcript = transcript
        self.facts = facts
        self.role = role
        self.flags = flags
        self.hint = hint
        self.allowedActions = allowedActions
        self.timeBucket = timeBucket
    }
}

public struct TranscriptLine: Codable, Sendable, Equatable, Hashable {
    public var speaker: Speaker
    public var text: String

    public init(speaker: Speaker, text: String) {
        self.speaker = speaker
        self.text = text
    }
}

/// The reducer's record of a visit, persisted after every change.
public struct VisitSnapshot: Codable, Sendable, Equatable {
    public var id: VisitID
    public var pressedAt: Date
    public var endedAt: Date?
    public var role: VisitorRole
    public var company: String?
    public var purpose: String?
    public var visitorName: String?
    public var message: String?
    public var flags: [ParcelFlag]
    public var amountYen: Int?
    public var headline: String
    public var line: String
    public var phase: VisitPhase
    public var outcome: VisitOutcome?
    public var ownerJoined: Bool
    public var ownerAtDoor: Bool
    public var takeoverAt: Date?
    public var floorDevice: DeviceID?
    public var pressCount: Int
    public var turns: Int
    public var language: String
    /// Perception's view of who this is, and the owner-facing label it produced (「以前にも来た方（11/09 昼）」).
    public var identity: IdentityFact?
    public var identityLabel: String?
    public var parcelLeft: Bool?

    public init(id: VisitID, pressedAt: Date) {
        self.id = id
        self.pressedAt = pressedAt
        role = .unknown
        flags = []
        headline = "来客"
        line = "執事が応対中"
        phase = .ringing
        ownerJoined = false
        ownerAtDoor = false
        pressCount = 1
        turns = 0
        language = "ja"
    }

    /// Quiet line shown when the visit is done (§0.8.3); the takeover suffix is added here only.
    public var quietLine: String {
        let base = "\(headline) — \(outcome?.phrase ?? line)"
        return ownerJoined && outcome != .ownerHandled ? base + "（途中からあなた）" : base
    }
}

public struct UtteranceRecord: Codable, Sendable, Equatable {
    public var visitId: VisitID
    public var speaker: Speaker
    public var text: String
    public var at: Date
    public var sentenceId: String?

    public init(visitId: VisitID, speaker: Speaker, text: String, at: Date, sentenceId: String? = nil) {
        self.visitId = visitId
        self.speaker = speaker
        self.text = text
        self.at = at
        self.sentenceId = sentenceId
    }
}

public enum VisitEffect: Codable, Sendable, Equatable {
    case openTalk
    case closeTalk(drain: Bool)
    case resetTalk(reopen: Bool)
    case speak([Sentence])
    case dropQueue(DropMode)
    case requestTurn(TurnRequest)
    case cancelBrain
    case liveActivity(LAUpdate)
    case notify(OwnerNotice)
    case announce(String)
    case persist(VisitSnapshot)
    case utterance(UtteranceRecord)
    case utteranceCut(visitId: VisitID, sentenceId: String, heardChars: Int)
    case utteranceDelivered(visitId: VisitID, clipId: String, at: Date)
    case schedule(TimerID, afterMs: Int)
    case cancel(TimerID)
    case floor(visitId: VisitID, device: DeviceID?)
    case commandResult(commandId: String, result: CommandResult)
    case visitEnded(VisitSnapshot)
}
