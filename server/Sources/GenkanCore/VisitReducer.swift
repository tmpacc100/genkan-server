import Foundation
import GenkanWire

/// Fine-grained stage of the active visit (design §5.2, revised §0.8.2).
public enum Stage: Codable, Sendable, Equatable {
    case greeting
    case listening
    case deciding(turn: Int)
    case speaking
    case waitingOwner(EscalationKind)
    case ownerTalking
    case ownerAtDoor
    case closing
}

/// Everything the reducer remembers about the active visit.
public struct VisitState: Codable, Sendable, Equatable {
    public var snap: VisitSnapshot
    public var stage: Stage
    public var sentenceCounter = 0
    /// Sentence ids queued but not yet finished, with their text.
    public var pending: [String: String] = [:]
    /// The last sentence of the current group; its finish moves the stage on.
    public var groupTail: String?
    public var transcript: [TranscriptLine] = []
    public var visitorSpoke = false
    public var visitorSpokeAfterButler = false
    public var lastClassification: Classification?
    public var okihaiRequested = false
    public var okihaiAccepted = false
    public var okihaiDeclined = false
    public var askedCompany = false
    public var askedMessage = false
    public var refused = false
    public var fuzaihyoRequested = false
    public var messageTaken = false
    public var circular = false
    /// The visitor's goodbye after a resolved visit has been answered once; later lines get silence.
    public var farewellSaid = false
    /// Times the end of a closed visit was postponed because the visitor was still at the door.
    public var endHolds = 0
    public var declinedMessage = false
    public var emergencyAt: Date?
    public var residentAsks = 0
    public var unresolvedTurns = 0
    /// Instructions the owner gave with the coach chips, in order.
    public var coached: [CoachChip] = []
    /// Started from the app (「玄関で話す」「執事に言わせる」), not by the bell.
    public var ownerInitiated = false
    /// The sentence already spoken for the turn Claude is still deciding (streamed early).
    public var earlySaid: String?
    public var announcement = false
    public var fillerCount = 0
    public var ownerSpoke = false
    public var takeoverCommand: String?
    public var bridgeArmed = false
    public var emergency = false
    public var laSeq = 0
    public var laStarted = false

    public init(snap: VisitSnapshot, stage: Stage) {
        self.snap = snap
        self.stage = stage
    }
}

/// State of the whole door, across visits.
public struct HouseState: Codable, Sendable, Equatable {
    public var current: VisitState?
    public var lastEnded: VisitSnapshot?
    public var personPresent = false
    public var degraded: [DegradedFlag] = []
    public var visitCounter = 0
    public var simulated = false
    /// True while the visitor of the last visit has stayed in view since it ended (linked revisit, §0.8.2).
    public var revisitLinkable = false

    public init(simulated: Bool = false) { self.simulated = simulated }
}

/// Immutable per-run configuration of the reducer.
public struct ReducerEnv: Sendable {
    public var rules: HouseRules
    public var calendar: Calendar
    public var classifier: RuleClassifier
    /// How long an uncertain turn waits for Claude before the template fallback, and when the filler line
    /// plays. Measured here: Opus 5.5 at effort low returns a whole door_turn in about 4 s (first tool delta
    /// median 2.95 s), so a 2.5 s deadline would discard nearly every answer (design §0.8.10).
    public var decisionDeadlineMs: Int
    public var fillerMs: Int
    /// AI応対: every reply to the visitor is written by Claude for what they just said; the classifier and the
    /// templates only give hints and cover a missed or rejected answer. Emergencies stay deterministic.
    public var aiReplies = false

    public init(rules: HouseRules = .default, calendar: Calendar = .tokyo, decisionDeadlineMs: Int = 4500, fillerMs: Int = 1300) {
        self.rules = rules
        self.calendar = calendar
        self.decisionDeadlineMs = decisionDeadlineMs
        self.fillerMs = fillerMs
        classifier = RuleClassifier()
    }

    public var catalog: TemplateCatalog { TemplateCatalog(rules: rules) }
}

/// The visit director: a pure function from (state, stamped input) to effects. It performs no I/O and
/// reads no clock; replaying an event log reproduces every decision (design §5.1, §5.7).
public struct VisitReducer: Sendable {
    public var state: HouseState
    public var env: ReducerEnv  // swapped only between visits (house rule edits)

    public init(state: HouseState = HouseState(), env: ReducerEnv = ReducerEnv()) {
        self.state = state
        self.env = env
    }

    // MARK: Entry point

    public mutating func reduce(_ input: Stamped<VisitInput>) -> [VisitEffect] {
        var fx = Effects(now: input.wall)
        let before = state.current?.snap
        switch input.value {
        case .press(let on): if on { onPress(&fx) }
        case .person(let on): onPerson(on, &fx)
        case .speech(let s): onSpeech(s, &fx)
        case .talk(let t): onTalk(t, &fx)
        case .brain(let b): onBrain(b, &fx)
        case .owner(let o): onOwner(o, &fx)
        case .timer(let t): onTimer(t, &fx)
        case .degraded(let flags):
            state.degraded = flags
            if state.current != nil { pushLA(&fx, alert: false) }
        case .identity(let fact): onIdentity(fact, &fx)
        case .parcel(let left):
            guard state.current != nil else { break }
            mutate { $0.snap.parcelLeft = left }
        }
        if let v = state.current, v.snap != before { fx.list.append(.persist(v.snap)) }
        return fx.list
    }

    // MARK: Press and presence

    private mutating func onPress(_ fx: inout Effects) {
        // A real ring during the butler's announcement: that visitor gets the full welcome.
        if let v = state.current, v.ownerInitiated, v.snap.floorDevice == nil {
            endVisit(&fx)
        }
        if var v = state.current {
            v.snap.pressCount += 1
            state.current = v
            switch v.stage {
            case .ownerTalking, .ownerAtDoor, .waitingOwner(.emergency):
                pushLA(&fx, alert: false)
            case .closing where v.refused:
                say(.salesRefuse2, &fx)
            default:
                if v.snap.pressCount >= 3 {
                    escalate(.pressAgain, line: "何度も呼び出しています", &fx)
                }
                say(.pressAgain, &fx)
                if v.snap.pressCount == 2 { pushLA(&fx, alert: false) }
            }
            return
        }
        // Linked revisit: the same visitor pressing again soon after a visit ended (§0.8.2).
        if let last = state.lastEnded, state.personPresent, state.revisitLinkable, let ended = last.endedAt,
           fx.now.timeIntervalSince(ended) < 600 {
            startVisit(&fx, linkedTo: last)
            return
        }
        startVisit(&fx, linkedTo: nil)
    }

    private mutating func startVisit(_ fx: inout Effects, linkedTo last: VisitSnapshot?) {
        state.visitCounter += 1
        let id = Self.visitId(fx.now, env.calendar, state.visitCounter)
        var snap = VisitSnapshot(id: id, pressedAt: fx.now)
        if let last {
            snap.role = last.role
            snap.company = last.company
            snap.headline = last.headline
            snap.line = "再訪問（2回目）"
        }
        state.current = VisitState(snap: snap, stage: .greeting)
        // The Live Activity starts first; every later change is an update to it.
        pushLA(&fx, kind: .start, alert: true)
        fx.list.append(.openTalk)
        fx.list.append(.schedule(.visitHardCap, afterMs: 300_000))
        fx.list.append(.schedule(.conversationCap, afterMs: Int(env.rules.conversationCapSeconds * 1000)))
        if let last, last.outcome == .refusedSales {
            sayGroup([.salesRefuse2], &fx)
            stage(.closing)
        } else if last != nil {
            sayGroup([.greetLinked], &fx)
        } else if env.rules.isNight(fx.now, calendar: env.calendar) {
            sayGroup([TemplateCatalog.greeting(at: fx.now, calendar: env.calendar), .greetNight], &fx)
        } else {
            sayGroup([TemplateCatalog.greeting(at: fx.now, calendar: env.calendar), .greetInvite], &fx, skippableLast: true)
        }
    }

    private mutating func onPerson(_ on: Bool, _ fx: inout Effects) {
        state.personPresent = on
        if !on { state.revisitLinkable = false }
        guard let v = state.current else { return }
        if on {
            fx.list.append(.cancel(.visitorGone))
            return
        }
        switch v.stage {
        // 5 s: long enough for the parcel check (2.6 s after the visitor walks away, confirmed 1 s later, §6.5).
        case .closing: fx.list.append(.schedule(.visitorGone, afterMs: 5000))
        case .ownerAtDoor, .ownerTalking: break
        default:
            // The D340W's person detection drops someone standing close under the camera (live 2026-11-11: two
            // visits ended 5 s into the greeting while the visitor was still there). Before the visitor has said
            // anything, the silence ladder decides; during a conversation the camera alone gets a longer grace.
            if v.visitorSpoke { fx.list.append(.schedule(.visitorGone, afterMs: 12_000)) }
        }
    }

    // MARK: Speech

    private mutating func onSpeech(_ s: SpeechFact, _ fx: inout Effects) {
        guard var v = state.current else { return }
        switch s {
        case .voiceStart:
            v.visitorSpoke = true
            state.current = v
            // Someone is talking at the door, whatever the camera thinks.
            if v.stage != .closing { fx.list.append(.cancel(.visitorGone)) }
            fx.list.append(.cancel(.silencePrompt))
            fx.list.append(.cancel(.silenceClose))
            switch v.stage {
            case .greeting: fx.list.append(.dropQueue(.skippable))
            case .speaking where v.groupTail != nil: fx.list.append(.dropQueue(.bargeIn))
            default: break
            }
        case .voiceEnd, .volatile:
            break
        case .final(let text, _):
            onVisitorFinal(text, &fx)
        case .ownerFinal(let text):
            v.transcript.append(TranscriptLine(speaker: .owner, text: text))
            if env.classifier.isOkihaiRequest(text) { v.okihaiRequested = true }
            v.ownerSpoke = true
            state.current = v
            fx.list.append(.utterance(UtteranceRecord(visitId: v.snap.id, speaker: .owner, text: text, at: fx.now)))
            fx.list.append(.cancel(.ownerSilence))
        }
    }

    private mutating func onVisitorFinal(_ text: String, _ fx: inout Effects) {
        guard var v = state.current else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        v.visitorSpoke = true
        v.visitorSpokeAfterButler = true
        v.transcript.append(TranscriptLine(speaker: .visitor, text: trimmed))
        let c = env.classifier.classify(trimmed)
        v.lastClassification = c
        if let company = c.company, v.snap.company == nil { v.snap.company = company }
        if !c.flags.isEmpty {
            v.snap.flags = Array(Set(v.snap.flags).union(c.flags)).sorted { $0.rawValue < $1.rawValue }
        }
        if let a = c.amountYen { v.snap.amountYen = a }
        state.current = v
        fx.list.append(.utterance(UtteranceRecord(visitId: v.snap.id, speaker: .visitor, text: trimmed, at: fx.now)))
        fx.list.append(.cancel(.silencePrompt))
        fx.list.append(.cancel(.silenceClose))

        // Nobody rang and the butler was only passing on the household's words: record what was said and let the
        // household decide (the butler never starts a conversation it did not open with R0).
        if v.ownerInitiated && v.snap.floorDevice == nil && c.intent != .emergency { return }

        // Emergencies are recognised in every state, first.
        if c.intent == .emergency {
            handleEmergency(&fx)
            return
        }
        switch v.stage {
        case .waitingOwner(.emergency):
            say(.emergencyFollow, &fx)
            return
        case .ownerTalking:
            if v.okihaiRequested && env.classifier.isOkihaiAcceptance(trimmed) { mutate { $0.okihaiAccepted = true } }
            fx.list.append(.schedule(.ownerSilence, afterMs: v.ownerInitiated ? 90_000 : 30_000))
            return
        case .ownerAtDoor:
            return
        default:
            break
        }
        decide(c, text: trimmed, &fx)
    }

    /// Decide the next move from the classifier; hand uncertain turns to Claude (design §7.5).
    private mutating func decide(_ c: Classification, text: String, _ fx: inout Effects) {
        guard var v = state.current else { return }
        v.snap.turns += 1
        state.current = v
        let turn = v.snap.turns
        if env.aiReplies {
            // While we wait for the owner about a parcel, the wait itself is the answer.
            if case .waitingOwner(let why) = v.stage, why == .parcelExclusion || why == .okihaiDeclined,
               [.affirmative, .farewell, .unknown, .negative, .delivery, .signatureNeeded, .postalRegistered].contains(c.intent) {
                return
            }
            // A visitor who already said goodbye to a finished visit is not answered again and again.
            if isResolved(v) && v.farewellSaid && [.affirmative, .farewell, .negative].contains(c.intent) {
                stage(.closing)
                return
            }
            askClaude(turn: turn, hint: c.intent, &fx)
            return
        }
        // After the visit is resolved, the visitor's acknowledgement or goodbye gets one short farewell and
        // then silence; repeating the last answer would sound like a stuck robot.
        if isResolved(v) && [.affirmative, .farewell, .unknown, .negative, .sales, .delivery].contains(c.intent) {
            if !v.farewellSaid {
                mutate { $0.farewellSaid = true }
                sayGroup([v.snap.role == .courier || v.snap.role == .postal ? .delivThanks : .closeGeneric], &fx)
            }
            stage(.closing)
            return
        }
        // While we wait for the owner about a parcel, 「はい」「分かりました」 just keep the wait going.
        if case .waitingOwner(let why) = v.stage, why == .parcelExclusion || why == .okihaiDeclined,
           [.affirmative, .farewell, .unknown, .negative, .delivery, .signatureNeeded, .postalRegistered].contains(c.intent) {
            return
        }
        // Replies to our own questions are resolved locally first.
        if v.okihaiRequested && !v.okihaiAccepted && !v.okihaiDeclined && (c.intent == .affirmative || c.intent == .delivery || c.intent == .unknown) {
            if env.classifier.isOkihaiAcceptance(text) {
                mutate { $0.okihaiAccepted = true }
                setLine("置き配をお受けいただきました", &fx)
                sayGroup([.delivThanks], &fx)
                stage(.closing)
                requestShadow(turn: turn, &fx)
                return
            }
        }
        if v.okihaiRequested && !v.okihaiAccepted && !v.okihaiDeclined && (c.intent == .negative || env.classifier.isOkihaiRefusal(text)) {
            mutate { $0.okihaiDeclined = true }
            escalate(.okihaiDeclined, line: "置き配できないそうです", &fx)
            sayGroup([.delivCheck], &fx)
            fx.list.append(.schedule(.exclusionWait, afterMs: Int(env.rules.exclusionWaitSeconds * 1000)))
            return
        }
        if v.askedMessage && !v.messageTaken && env.classifier.isDecline(text) {
            mutate { $0.declinedMessage = true }
            setLine("伝言なしで帰られました", &fx)
            sayGroup([.closeGeneric], &fx)
            stage(.closing)
            return
        }
        if v.askedMessage && !v.messageTaken && [.unknown, .neighbor, .survey, .affirmative, .farewell].contains(c.intent) {
            mutate { $0.messageTaken = true; $0.snap.message = text }
            sayGroup([.msgDone], &fx)
            stage(.closing)
            requestShadow(turn: turn, &fx)
            return
        }
        if v.askedCompany && env.rules.refuseSales && c.intent != .emergency {
            if c.intent == .sales || c.intent == .unknown || c.intent == .affirmative || c.intent == .survey {
                refuseSales(&fx)
                requestShadow(turn: turn, &fx)
                return
            }
        }
        if c.confidence >= 0.8 || c.intent == .affirmative || c.intent == .negative {
            if act(on: c, text: text, &fx) {
                requestShadow(turn: turn, &fx)
                return
            }
        }
        askClaude(turn: turn, hint: c.intent, &fx)
    }

    /// Claude decides; the filler and the deadline keep the visitor from dead air.
    private mutating func askClaude(turn: Int, hint: VisitorIntent, _ fx: inout Effects) {
        guard let v = state.current else { return }
        mutate { $0.earlySaid = nil }
        stage(.deciding(turn: turn))
        fx.list.append(.requestTurn(turnRequest(turn: turn, shadow: false, hint: hint)))
        let fillerMs = v.fillerCount < 2 ? env.fillerMs : 99_000
        fx.list.append(.schedule(.filler, afterMs: fillerMs))
        fx.list.append(.schedule(.decisionDeadline, afterMs: env.decisionDeadlineMs))
    }

    /// Act on a confident classification. Returns false when the intent needs Claude.
    @discardableResult
    private mutating func act(on c: Classification, text: String, _ fx: inout Effects) -> Bool {
        guard let v = state.current else { return false }
        switch c.intent {
        case .delivery:
            setRole(.courier, company: c.company ?? v.snap.company, &fx)
            if v.okihaiRequested { return false }
            mutate { $0.okihaiRequested = true }
            setLine("置き配をお願いしています", &fx)
            sayGroup([.delivOkihai], &fx)
            stage(.speaking)
        case .signatureNeeded, .postalRegistered:
            setRole(c.intent == .postalRegistered ? .postal : .courier, company: c.company ?? v.snap.company, &fx)
            let flags = Set(v.snap.flags).union(c.flags)
            let template: TemplateID
            let line: String
            if flags.contains(.payment) {
                template = .delivPayment
                if let a = v.snap.amountYen ?? c.amountYen {
                    line = "代引き \(a.formatted(.number.grouping(.automatic)))円"
                } else {
                    line = "代引き・着払い"
                }
            } else if flags.contains(.cool) {
                template = .delivCool
                line = "クール便"
            } else {
                template = .delivSignature
                line = "書留・サインが必要です"
            }
            escalate(.parcelExclusion, line: line, &fx)
            sayGroup([template], &fx)
            fx.list.append(.schedule(.exclusionWait, afterMs: Int(env.rules.exclusionWaitSeconds * 1000)))
        case .sales:
            setRole(.sales, company: v.snap.company, &fx)
            if !env.rules.refuseSales {
                // The owner allows sales visits: take a message like any other visitor.
                askMessage(&fx)
            } else if v.askedCompany || v.snap.company != nil {
                refuseSales(&fx)
            } else {
                mutate { $0.askedCompany = true }
                setLine("用件を確認中", &fx)
                sayGroup([.salesAsk], &fx)
                stage(.speaking)
            }
        case .neighborCircular:
            setRole(.neighbor, company: nil, &fx)
            mutate { $0.circular = true }
            setLine("回覧板", &fx)
            sayGroup([.circularAccept], &fx)
            stage(.closing)
        case .neighbor, .survey:
            setRole(c.intent == .neighbor ? .neighbor : .survey, company: nil, &fx)
            askMessage(&fx)
        case .utility:
            setRole(.utility, company: nil, &fx)
            mutate { $0.askedMessage = true }
            setLine("点検の連絡", &fx)
            sayGroup([.utilityAsk], &fx)
            stage(.speaking)
        case .residentRequest, .occupancyProbe:
            mutate { $0.residentAsks += 1 }
            if (state.current?.residentAsks ?? 0) >= 2 {
                escalate(.residentTwice, line: "家の方を呼んでほしいそうです", &fx)
                mutate { $0.askedMessage = true }
                sayGroup([c.intent == .residentRequest ? .guardResident : .guardQuestion], &fx)
            } else {
                sayGroup([c.intent == .residentRequest ? .guardResident : .guardQuestion], &fx)
                mutate { $0.askedMessage = true }
                stage(.speaking)
            }
        case .doorRequest:
            if v.snap.role == .household {
                escalate(.householdDoor, line: "開けてほしいそうです", &fx)
                sayGroup([.householdDoor], &fx)
            } else {
                mutate { $0.askedMessage = true }
                sayGroup([.guardDoor], &fx)
                stage(.speaking)
            }
        case .household:
            setRole(.household, company: nil, &fx)
            setHeadline("家族らしき方", &fx)
            escalate(.householdDoor, line: "開けてほしいそうです", &fx)
            sayGroup([.householdDoor], &fx)
        case .addressCheck:
            sayGroup([.guardAddress], &fx)
            stage(.speaking)
        case .askIsHuman:
            sayGroup([.guardHuman], &fx)
            stage(.speaking)
        case .police:
            setRole(.police, company: nil, &fx)
            escalate(.police, line: "警察の方が来ています", &fx)
            mutate { $0.askedMessage = true }
            sayGroup([.policeVisit], &fx)
        case .farewell:
            sayGroup([.closeGeneric], &fx)
            stage(.closing)
        case .affirmative, .negative, .unknown:
            return false
        case .emergency:
            handleEmergency(&fx)
        }
        return true
    }

    private func isResolved(_ v: VisitState) -> Bool {
        v.okihaiAccepted || v.refused || v.fuzaihyoRequested || v.messageTaken || v.circular || v.declinedMessage
    }

    private mutating func askMessage(_ fx: inout Effects) {
        mutate { $0.askedMessage = true }
        setLine("用件を伺っています", &fx)
        sayGroup([.msgAsk], &fx)
        stage(.speaking)
    }

    private mutating func refuseSales(_ fx: inout Effects) {
        mutate { $0.refused = true }
        setRole(.sales, company: state.current?.snap.company, &fx)
        var group: [TemplateID] = [.salesRefuse]
        if env.rules.allowFlyers { group.append(.salesFlyers) }
        sayGroup(group, &fx)
        stage(.closing)
    }

    private mutating func handleEmergency(_ fx: inout Effects) {
        guard let v = state.current else { return }
        if v.emergency {
            // The volatile transcript already raised it; its own final must not get a follow-up.
            if let at = v.emergencyAt, fx.now.timeIntervalSince(at) < 8 { return }
            if case .ownerTalking = v.stage { return }
            if case .ownerAtDoor = v.stage { return }
            say(.emergencyFollow, &fx)
            return
        }
        mutate { $0.emergency = true; $0.emergencyAt = fx.now }
        switch v.stage {
        case .ownerTalking, .ownerAtDoor:
            // The owner is on the line: alert them loudly, never talk over them.
            setHeadline("緊急の可能性", &fx)
            escalate(.emergency, line: "緊急の知らせ — 確認してください", &fx)
            fx.list.append(.announce("玄関で緊急の知らせがあります。確認してください。"))
            return
        default:
            break
        }
        fx.list.append(.cancel(.decisionDeadline))
        fx.list.append(.cancel(.filler))
        fx.list.append(.cancelBrain)
        fx.list.append(.dropQueue(.bargeIn))
        setHeadline("緊急の可能性", &fx)
        escalate(.emergency, line: "緊急の知らせ — 確認してください", &fx)
        sayGroup([.emergency], &fx)
        fx.list.append(.announce("玄関で緊急の知らせがあります。確認してください。"))
        fx.list.append(.schedule(.emergencyRealert, afterMs: 30_000))
    }

    // MARK: Talk

    private mutating func onTalk(_ t: TalkFact, _ fx: inout Effects) {
        guard var v = state.current else { return }
        switch t {
        case .opened, .closed:
            break
        case .failed, .busy:
            if !state.degraded.contains(.voiceOff) {
                state.degraded.append(t == .busy ? .otherTalker : .voiceOff)
                pushLA(&fx, alert: false)
                fx.list.append(.notify(OwnerNotice(visitId: v.snap.id, level: .timeSensitive, title: v.snap.headline,
                                                   body: t == .busy ? "他の端末が通話中です" : "音声が使えません。応答できていません")))
            }
        case .sentenceStarted(let id):
            if let text = v.pending[id] {
                fx.list.append(.utterance(UtteranceRecord(visitId: v.snap.id, speaker: .butler, text: text, at: fx.now, sentenceId: id)))
            }
        case .sentenceFinished(let id):
            v.pending[id] = nil
            state.current = v
            if id == v.groupTail { groupFinished(&fx) }
        case .cut(let id, let heard):
            v.pending[id] = nil
            if id == v.groupTail { v.groupTail = nil }
            state.current = v
            fx.list.append(.utteranceCut(visitId: v.snap.id, sentenceId: id, heardChars: heard))
        case .ready:
            if case .ownerTalking = v.stage {
                fx.list.append(.speak([Sentence(id: nextSentenceId(), text: "♪", lane: .cue)]))
                if !(state.current?.ownerSpoke ?? true) { fx.list.append(.schedule(.bridgeCap, afterMs: 4000)) }
            }
        case .ownerAudioPlayed(let clip):
            fx.list.append(.utteranceDelivered(visitId: v.snap.id, clipId: clip, at: fx.now))
        }
    }

    /// The last queued sentence finished playing: move the stage on.
    private mutating func groupFinished(_ fx: inout Effects) {
        guard var v = state.current else { return }
        v.groupTail = nil
        state.current = v
        switch v.stage {
        case .greeting, .speaking:
            stage(.listening)
            pushLA(&fx, alert: false, activity: .listening)
            if !(v.okihaiRequested && state.personPresent) || !v.visitorSpokeAfterButler {
                fx.list.append(.schedule(.silencePrompt, afterMs: Int(env.rules.silencePromptSeconds * 1000)))
            }
            mutate { $0.visitorSpokeAfterButler = false }
        case .closing:
            fx.list.append(.schedule(.endHold, afterMs: 10_000))
            if !state.personPresent { fx.list.append(.schedule(.visitorGone, afterMs: 3000)) }
        default:
            break
        }
    }

    // MARK: Brain

    private mutating func onBrain(_ b: BrainResult, _ fx: inout Effects) {
        guard var v = state.current else { return }
        switch b {
        case .facts(_, let facts):
            merge(facts, into: &v)
            state.current = v
            refreshHeadline(&fx)
        case .miss(let turn, _):
            guard case .deciding(let t) = v.stage, t == turn else { return }
            fallback(&fx)
        case .early(let turn, let sentence):
            // Speak Claude's first sentence while it is still writing the rest; the turn stays open for the decision.
            guard case .deciding(let t) = v.stage, t == turn, v.earlySaid == nil, !sentence.isEmpty else { return }
            v.earlySaid = sentence
            state.current = v
            fx.list.append(.cancel(.filler))
            sayFree([sentence], &fx)
        case .decision(let turn, let d):
            merge(d.facts, into: &v)
            state.current = v
            refreshHeadline(&fx)
            // A superseded turn contributes facts only, never actions (§0.8.5).
            guard case .deciding(let t) = v.stage, t == turn else { return }
            fx.list.append(.cancel(.decisionDeadline))
            fx.list.append(.cancel(.filler))
            apply(d, &fx)
        }
    }

    private mutating func apply(_ d: Decision, _ fx: inout Effects) {
        let early = state.current?.earlySaid
        var sentences = d.say.filter { !$0.isEmpty }
        // The first sentence may already be playing (streamed early): say only the rest, and no template on top of it.
        if let early, sentences.first == early { sentences.removeFirst() }
        mutate { $0.earlySaid = nil }
        func speakOr(_ template: TemplateID) {
            if !sentences.isEmpty { sayFree(sentences, &fx) } else if early == nil { sayGroup([template], &fx) }
        }
        switch d.action {
        case .requestOkihai:
            mutate { $0.okihaiRequested = true }
            setRole(.courier, company: state.current?.snap.company, &fx)
            setLine("置き配をお願いしています", &fx)
            speakOr(.delivOkihai)
            stage(.speaking)
        case .requestSignatureWait:
            escalate(.parcelExclusion, line: "サイン・支払いが必要です", &fx)
            speakOr(.delivSignature)
            fx.list.append(.schedule(.exclusionWait, afterMs: Int(env.rules.exclusionWaitSeconds * 1000)))
        case .requestFuzaihyo:
            mutate { $0.fuzaihyoRequested = true }
            speakOr(.delivFuzaihyo)
            stage(.closing)
        case .askCompany:
            mutate { $0.askedCompany = true }
            setRole(.sales, company: state.current?.snap.company, &fx)
            speakOr(.salesAsk)
            stage(.speaking)
        case .refuseSales:
            mutate { $0.refused = true }
            setRole(.sales, company: state.current?.snap.company, &fx)
            speakOr(.salesRefuse)
            stage(.closing)
        case .acceptCircular:
            mutate { $0.circular = true }
            setRole(.neighbor, company: nil, &fx)
            speakOr(.circularAccept)
            stage(.closing)
        case .takeMessage:
            if state.current?.askedMessage == true {
                mutate { $0.messageTaken = true }
                speakOr(.msgDone)
                stage(.closing)
            } else {
                mutate { $0.askedMessage = true }
                setLine("用件を伺っています", &fx)
                speakOr(.msgAsk)
                stage(.speaking)
            }
        case .closeThanks:
            // A goodbye after the visitor left a message (Claude extracted it) settles the visit as a message.
            mutate {
                $0.farewellSaid = true
                if $0.snap.message?.isEmpty == false { $0.messageTaken = true }
            }
            speakOr(.closeGeneric)
            stage(.closing)
        case .answerNone:
            speakOr(.guardQuestion)
            stage(.speaking)
        case .emergencyGuidance:
            handleEmergency(&fx)
        case .escalate:
            escalate(.unresolved, line: "確認が必要です", &fx)
            speakOr(.msgAsk)
        case .freeReply:
            // In AI応対 answering in its own words is the normal turn, not a sign of being stuck; Claude escalates
            // explicitly when it needs the household.
            if !env.aiReplies { mutate { $0.unresolvedTurns += 1 } }
            speakOr(.msgAsk)
            stage(.speaking)
            if (state.current?.unresolvedTurns ?? 0) >= env.rules.unresolvedTurnsToEscalate {
                escalate(.unresolved, line: "確認が必要です", &fx)
            }
        }
    }

    /// Claude missed its deadline: act on the classifier's best guess, else take a message (J2).
    private mutating func fallback(_ fx: inout Effects) {
        guard let v = state.current else { return }
        fx.list.append(.cancel(.decisionDeadline))
        fx.list.append(.cancel(.filler))
        fx.list.append(.cancelBrain)
        // Claude's first sentence was already said: the visitor has an answer, so listen instead of adding a template.
        if v.earlySaid != nil {
            mutate { $0.earlySaid = nil }
            stage(.listening)
            fx.list.append(.schedule(.silencePrompt, afterMs: Int(env.rules.silencePromptSeconds * 1000)))
            return
        }
        if let c = v.lastClassification, c.intent != .unknown, c.intent != .affirmative, c.intent != .negative,
           act(on: c, text: v.transcript.last?.text ?? "", &fx) {
            return
        }
        if v.askedMessage {
            mutate { $0.messageTaken = true; $0.snap.message = v.transcript.last(where: { $0.speaker == .visitor })?.text }
            sayGroup([.msgDone], &fx)
            stage(.closing)
        } else {
            askMessage(&fx)
        }
    }

    private func merge(_ f: VisitFacts, into v: inout VisitState) {
        if let c = f.company, !c.isEmpty, v.snap.company == nil { v.snap.company = c }
        if let p = f.purpose, !p.isEmpty { v.snap.purpose = p }
        if let n = f.visitorName, !n.isEmpty { v.snap.visitorName = n }
        if let m = f.messageForOwner, !m.isEmpty { v.snap.message = m }
    }

    // MARK: Owner

    private mutating func onOwner(_ o: OwnerCommand, _ fx: inout Effects) {
        guard var v = state.current else {
            if case .takeover(let id, _, _) = o { fx.list.append(.commandResult(commandId: id, result: .noVisit)) }
            if case .handback(let id, _) = o { fx.list.append(.commandResult(commandId: id, result: .noVisit)) }
            if case .openDoor(let id, let device) = o { openDoor(device: device, commandId: id, &fx) }
            if case .announce(let id, _, let text) = o { announce(text, commandId: id, &fx) }
            return
        }
        switch o {
        case .takeover(let commandId, let device, let force):
            if let holder = v.snap.floorDevice {
                if holder == device {
                    fx.list.append(.commandResult(commandId: commandId, result: .alreadyOwner))
                    return
                }
                if !force {
                    fx.list.append(.commandResult(commandId: commandId, result: .floorBusy))
                    return
                }
            }
            fx.list.append(.cancelBrain)
            for t in [TimerID.silencePrompt, .silenceClose, .decisionDeadline, .filler, .exclusionWait, .conversationCap, .endHold] {
                fx.list.append(.cancel(t))
            }
            fx.list.append(.dropQueue(.all))
            fx.list.append(.resetTalk(reopen: true))
            v.snap.floorDevice = device
            v.snap.ownerJoined = true
            v.snap.takeoverAt = fx.now
            v.snap.phase = .ownerTalking
            v.stage = .ownerTalking
            v.ownerSpoke = false
            v.takeoverCommand = commandId
            v.groupTail = nil
            v.pending.removeAll()
            v.transcript.append(TranscriptLine(speaker: .system, text: "（ここから家の者が応対）"))
            state.current = v
            fx.list.append(.floor(visitId: v.snap.id, device: device))
            fx.list.append(.commandResult(commandId: commandId, result: .granted))
            fx.list.append(.utterance(UtteranceRecord(visitId: v.snap.id, speaker: .system, text: "ここから家の者が応対", at: fx.now)))
            fx.list.append(.schedule(.ownerCap, afterMs: 300_000))
            setLine("あなたが応対中", &fx)
        case .rendered(_, let device):
            guard case .ownerTalking = v.stage, v.snap.floorDevice == device, !v.ownerSpoke, !v.bridgeArmed else { return }
            v.bridgeArmed = true
            state.current = v
            fx.list.append(.schedule(.bridge, afterMs: 2500))
        case .pttStart(let device):
            guard v.snap.floorDevice == device else { return }
            v.ownerSpoke = true
            state.current = v
            fx.list.append(.cancel(.bridge))
            fx.list.append(.cancel(.bridgeCap))
            fx.list.append(.cancel(.ownerSilence))
        case .pttEnd:
            break
        case .quick(let commandId, _, let phrase):
            v.ownerSpoke = true
            if phrase == .leaveAtDoor { v.okihaiRequested = true }
            state.current = v
            fx.list.append(.cancel(.bridge))
            fx.list.append(.cancel(.bridgeCap))
            fx.list.append(.cancel(.ownerSilence))
            relay(.relayQuick, phrase.phrase, &fx)
            fx.list.append(.commandResult(commandId: commandId, result: .accepted))
            if phrase == .comingNow { ownerAtDoor(&fx) }
        case .dictation(let commandId, _, let text):
            let clean = String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(60))
            guard !clean.isEmpty else { return }
            v.ownerSpoke = true
            if env.classifier.isOkihaiRequest(clean) { v.okihaiRequested = true }
            state.current = v
            fx.list.append(.cancel(.bridge))
            fx.list.append(.cancel(.bridgeCap))
            relay(.relayText, clean, &fx)
            fx.list.append(.commandResult(commandId: commandId, result: .accepted))
        case .atDoor(let commandId, _):
            relay(.relayQuick, QuickPhrase.comingNow.phrase, &fx)
            ownerAtDoor(&fx)
            fx.list.append(.commandResult(commandId: commandId, result: .accepted))
        case .handback(let commandId, _):
            handBack(&fx)
            fx.list.append(.commandResult(commandId: commandId, result: .accepted))
        case .coach(let commandId, _, let chip):
            coach(chip, commandId: commandId, &fx)
        case .end:
            endVisit(&fx)
        case .openDoor(let commandId, let device):
            // Someone is already at the door: this is an ordinary takeover.
            onOwner(.takeover(commandId: commandId, device: device, force: false), &fx)
        case .announce(let commandId, let device, let text):
            onOwner(.dictation(commandId: commandId, device: device, text: text), &fx)
        }
    }

    // MARK: Owner-initiated sessions (no bell)

    private mutating func startOwnerSession(headline: String, device: DeviceID?, _ fx: inout Effects) {
        state.visitCounter += 1
        let id = Self.visitId(fx.now, env.calendar, state.visitCounter)
        var snap = VisitSnapshot(id: id, pressedAt: fx.now)
        snap.headline = headline
        snap.floorDevice = device
        snap.phase = device == nil ? .conversing : .ownerTalking
        var v = VisitState(snap: snap, stage: device == nil ? .closing : .ownerTalking)
        v.ownerInitiated = true
        v.ownerSpoke = true   // no 「ここからは家の者が…」 bridge: nobody was talking to the butler
        state.current = v
        // No Live Activity start: the owner is the one starting it, there is nothing to ring about.
        fx.list.append(.schedule(.visitHardCap, afterMs: 300_000))
    }

    /// 「玄関で話す」: the door speaker is the owner's until they end it or stop talking for a while.
    private mutating func openDoor(device: DeviceID, commandId: String, _ fx: inout Effects) {
        startOwnerSession(headline: "玄関で呼びかけ", device: device, &fx)
        setLine("あなたが話しています", &fx, push: false)
        guard let v = state.current else { return }
        fx.list.append(.floor(visitId: v.snap.id, device: device))
        fx.list.append(.utterance(UtteranceRecord(visitId: v.snap.id, speaker: .system, text: "家の者が玄関に呼びかけ", at: fx.now)))
        fx.list.append(.speak([Sentence(id: nextSentenceId(), text: "♪", template: nil, lane: .cue)]))
        fx.list.append(.schedule(.ownerSilence, afterMs: 90_000))
        fx.list.append(.schedule(.ownerCap, afterMs: 300_000))
        fx.list.append(.commandResult(commandId: commandId, result: .granted))
    }

    /// 「執事に言わせる」: the butler says it, attributed to the household, then the session closes by itself.
    private mutating func announce(_ text: String, commandId: String, _ fx: inout Effects) {
        let clean = String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(60))
        guard !clean.isEmpty else {
            fx.list.append(.commandResult(commandId: commandId, result: .rejected))
            return
        }
        startOwnerSession(headline: "執事からのお知らせ", device: nil, &fx)
        mutate { $0.announcement = true }
        setLine("「\(clean)」", &fx, push: false)
        let counter = state.current?.sentenceCounter ?? 0
        relay(.relayText, clean, &fx)
        // The session closes once the last relayed sentence has played (closing → endHold / visitorGone).
        if let v = state.current, v.sentenceCounter > counter { mutate { $0.groupTail = "\(v.snap.id)-s\(v.sentenceCounter)" } }
        fx.list.append(.commandResult(commandId: commandId, result: .accepted))
    }

    private mutating func relay(_ template: TemplateID, _ text: String, _ fx: inout Effects) {
        guard let v = state.current else { return }
        let texts = env.catalog.sentences(template, relay: text)
        // A second tap (phone + Watch, or an impatient double tap) arrives while the first relay is still
        // queued or playing: speaking it twice doubles the echo window and talks over the visitor's reply.
        if !texts.isEmpty, texts.allSatisfy({ t in v.pending.values.contains(t) }) { return }
        let sentences = texts.map {
            Sentence(id: nextSentenceId(), text: $0, template: template, lane: .relay)
        }
        mutate { for s in sentences { $0.pending[s.id] = s.text } }
        fx.list.append(.speak(sentences))
        _ = v
    }

    /// The owner steers the butler without taking the floor. The butler stops deciding, finishes what it is saying
    /// (the greeting always says it is automated and recording, R0; a cut mid-word sounds broken), drops only the
    /// skippable invitation and says the chosen line next.
    private mutating func coach(_ chip: CoachChip, commandId: String, _ fx: inout Effects) {
        guard let v = state.current else { return }
        // While the owner holds the floor, or after they said they are coming, the butler stays quiet.
        if v.snap.floorDevice != nil || v.stage == .ownerAtDoor {
            fx.list.append(.commandResult(commandId: commandId, result: .floorBusy))
            return
        }
        if v.coached.contains(chip) {
            fx.list.append(.commandResult(commandId: commandId, result: .alreadyOwner))
            return
        }
        for t in [TimerID.silencePrompt, .silenceClose, .decisionDeadline, .filler, .exclusionWait, .conversationCap] {
            fx.list.append(.cancel(t))
        }
        fx.list.append(.cancelBrain)
        fx.list.append(.dropQueue(.skippable))
        mutate {
            $0.coached.append(chip)
            $0.transcript.append(TranscriptLine(speaker: .system, text: "（家の者の指示：\(chip.label)）"))
        }
        fx.list.append(.utterance(UtteranceRecord(visitId: v.snap.id, speaker: .system, text: "家の者の指示：\(chip.label)", at: fx.now)))
        switch chip {
        case .okihai:
            mutate { $0.okihaiRequested = true; $0.okihaiDeclined = false }
            setRole(v.snap.role == .postal ? .postal : .courier, company: v.snap.company, &fx)
            setLine("置き配をお願いしています", &fx)
            sayGroup([.delivOkihai], &fx)
            stage(.speaking)
        case .redelivery:
            mutate { $0.fuzaihyoRequested = true }
            setRole(v.snap.role == .postal ? .postal : .courier, company: v.snap.company, &fx)
            setLine("再配達をお願いしています", &fx)
            sayGroup([.delivRedelivery, .delivThanks], &fx)
            stage(.closing)
        case .refuse:
            mutate { $0.refused = true }
            setLine("お断りしています", &fx)
            var group: [TemplateID] = [.salesRefuse]
            if env.rules.allowFlyers && v.snap.role == .sales { group.append(.salesFlyers) }
            sayGroup(group, &fx)
            stage(.closing)
        case .message:
            askMessage(&fx)
        }
        fx.list.append(.commandResult(commandId: commandId, result: .accepted))
    }

    private mutating func ownerAtDoor(_ fx: inout Effects) {
        guard var v = state.current else { return }
        for t in [TimerID.silencePrompt, .silenceClose, .decisionDeadline, .filler, .exclusionWait, .conversationCap, .bridge, .bridgeCap, .ownerSilence] {
            fx.list.append(.cancel(t))
        }
        fx.list.append(.cancelBrain)
        v.snap.ownerAtDoor = true
        v.snap.ownerJoined = true
        v.stage = .ownerAtDoor
        state.current = v
        fx.list.append(.closeTalk(drain: true))
        setLine("あなたが対応", &fx)
    }

    private mutating func handBack(_ fx: inout Effects) {
        guard var v = state.current, v.snap.floorDevice != nil else { return }
        // Nobody rang: there is no visitor to hand back to.
        if v.ownerInitiated {
            endVisit(&fx)
            return
        }
        v.snap.floorDevice = nil
        v.bridgeArmed = false
        state.current = v
        for t in [TimerID.bridge, .bridgeCap, .ownerSilence, .ownerCap] { fx.list.append(.cancel(t)) }
        fx.list.append(.floor(visitId: v.snap.id, device: nil))
        if v.okihaiAccepted {
            setLine("置き配をお受けいただきました", &fx)
            sayGroup([.delivThanks], &fx)
            stage(.closing)
        } else if v.messageTaken || v.refused || v.circular {
            sayGroup([.closeGeneric], &fx)
            stage(.closing)
        } else {
            setLine("執事が応対中", &fx)
            sayGroup([.handbackResume], &fx)
            stage(.speaking)
        }
    }

    // MARK: Timers

    private mutating func onTimer(_ t: TimerID, _ fx: inout Effects) {
        guard let v = state.current else { return }
        switch t {
        case .silencePrompt:
            guard case .listening = v.stage else { return }
            sayGroup([.silencePrompt], &fx)
            stage(.speaking)
            fx.list.append(.schedule(.silenceClose, afterMs: Int(env.rules.silenceCloseSeconds * 1000)))
        case .silenceClose:
            guard case .listening = v.stage else { return }
            sayGroup([.silenceClose], &fx)
            stage(.closing)
        case .filler:
            guard case .deciding = v.stage else { return }
            mutate { $0.fillerCount += 1 }
            // In AI応対 Claude's first sentence follows within a second or two: a long filler would hold it back.
            say(v.fillerCount == 0 || env.aiReplies ? .fillerShort : .filler, &fx)
        case .decisionDeadline:
            guard case .deciding = v.stage else { return }
            fallback(&fx)
        case .exclusionWait:
            switch v.stage {
            case .waitingOwner(.parcelExclusion), .waitingOwner(.okihaiDeclined):
                mutate { $0.fuzaihyoRequested = true }
                sayGroup([.delivFuzaihyo], &fx)
                stage(.closing)
            default:
                break
            }
        case .bridge, .bridgeCap:
            guard case .ownerTalking = v.stage, !v.ownerSpoke else { return }
            fx.list.append(.cancel(.bridge))
            fx.list.append(.cancel(.bridgeCap))
            mutate { $0.ownerSpoke = true }   // the bridge plays once
            fx.list.append(.speak([Sentence(id: nextSentenceId(), text: env.catalog.sentences(.handoverBridge)[0],
                                            template: .handoverBridge, lane: .cue)]))
        case .ownerSilence, .ownerCap:
            guard case .ownerTalking = v.stage else { return }
            handBack(&fx)
        case .conversationCap:
            switch v.stage {
            case .listening, .speaking, .deciding:
                mutate { $0.messageTaken = true }
                sayGroup([.capClose], &fx)
                stage(.closing)
            default: break
            }
        case .visitHardCap, .visitorGone, .endHold:
            if t == .endHold, v.stage != .closing { return }
            // A visitor still on camera often has one more line (「はい、置いておきますね」); keep the
            // conversation open a little longer so it lands in this visit, not in silence.
            if t == .endHold, state.personPresent, v.endHolds < 2 {
                mutate { $0.endHolds += 1 }
                fx.list.append(.schedule(.endHold, afterMs: 10_000))
                return
            }
            if t == .visitorGone, state.personPresent { return }
            endVisit(&fx)
        case .emergencyRealert:
            guard v.emergency else { return }
            fx.list.append(.notify(OwnerNotice(visitId: v.snap.id, level: .timeSensitive, title: "玄関で緊急の知らせ",
                                               body: "確認してください")))
            fx.list.append(.announce("玄関で緊急の知らせがあります。確認してください。"))
            fx.list.append(.schedule(.emergencyRealert, afterMs: 30_000))
        }
    }

    // MARK: Ending

    private mutating func endVisit(_ fx: inout Effects) {
        guard var v = state.current else { return }
        v.snap.outcome = v.snap.outcome ?? outcome(for: v)
        v.snap.endedAt = fx.now
        v.snap.phase = .done
        v.snap.line = v.snap.outcome?.phrase ?? v.snap.line
        v.snap.floorDevice = nil
        state.current = v
        for t in TimerID.allCases { fx.list.append(.cancel(t)) }
        fx.list.append(.cancelBrain)
        fx.list.append(.closeTalk(drain: true))
        pushLA(&fx, kind: .end, alert: false, activity: .idle)
        fx.list.append(.persist(v.snap))
        fx.list.append(.visitEnded(v.snap))
        state.lastEnded = v.snap
        state.revisitLinkable = state.personPresent
        state.current = nil
    }

    private func outcome(for v: VisitState) -> VisitOutcome {
        if v.emergency { return .emergencyNotified }
        if v.ownerInitiated { return v.announcement ? .announced : .ownerCalled }
        if v.snap.ownerAtDoor { return .ownerHandled }
        if v.okihaiAccepted || (v.okihaiRequested && !v.okihaiDeclined && !v.fuzaihyoRequested && v.snap.role == .courier) { return .okihai }
        if v.fuzaihyoRequested { return .fuzaihyo }
        if v.refused { return .refusedSales }
        if v.circular { return .circularAccepted }
        if v.snap.role == .police { return .policeMessage }
        if v.messageTaken { return .messageTaken }
        if v.declinedMessage { return .noMessage }
        if v.snap.ownerJoined { return .ownerHandled }
        if !v.visitorSpoke { return v.snap.turns == 0 && v.stage == .greeting ? .leftBeforeAnswer : .leftSilent }
        return .leftDuringConversation
    }

    // MARK: Helpers

    private mutating func mutate(_ body: (inout VisitState) -> Void) {
        guard var v = state.current else { return }
        body(&v)
        state.current = v
    }

    private mutating func stage(_ s: Stage) {
        mutate { v in
            v.stage = s
            switch s {
            case .waitingOwner: v.snap.phase = .needsOwner
            case .ownerTalking: v.snap.phase = .ownerTalking
            case .greeting: v.snap.phase = .ringing
            default: if v.snap.phase != .needsOwner || s == .closing { v.snap.phase = .conversing }
            }
        }
    }

    private mutating func nextSentenceId() -> String {
        var id = "s0"
        mutate { v in
            v.sentenceCounter += 1
            id = "\(v.snap.id)-s\(v.sentenceCounter)"
        }
        return id
    }

    private mutating func say(_ template: TemplateID, _ fx: inout Effects) {
        sayGroup([template], &fx)
    }

    /// Queue the sentences of one or more templates as one group; the group's tail moves the stage on.
    private mutating func sayGroup(_ templates: [TemplateID], _ fx: inout Effects, skippableLast: Bool = false) {
        if templates.contains(where: { [.delivThanks, .closeGeneric, .msgDone].contains($0) }) { mutate { $0.farewellSaid = true } }
        var sentences: [Sentence] = []
        for (i, t) in templates.enumerated() {
            let skippable = skippableLast && i == templates.count - 1
            for text in env.catalog.sentences(t) {
                sentences.append(Sentence(id: nextSentenceId(), text: text, template: t, lane: .butler, skippable: skippable))
            }
        }
        enqueue(sentences, &fx)
    }

    private mutating func sayFree(_ texts: [String], _ fx: inout Effects) {
        enqueue(texts.map { Sentence(id: nextSentenceId(), text: $0, template: nil, lane: .butler) }, &fx)
    }

    private mutating func enqueue(_ sentences: [Sentence], _ fx: inout Effects) {
        guard !sentences.isEmpty else { return }
        mutate { v in
            for s in sentences { v.pending[s.id] = s.text }
            v.groupTail = sentences.last?.id
        }
        fx.list.append(.speak(sentences))
        pushLA(&fx, alert: false, activity: .speaking)
    }

    private mutating func escalate(_ kind: EscalationKind, line: String, _ fx: inout Effects) {
        guard let v = state.current else { return }
        stage(.waitingOwner(kind))
        setLine(line, &fx, push: false)
        let level: NoticeLevel = (kind == .emergency || kind == .police || kind == .householdDoor || kind == .parcelExclusion
                                  || !env.rules.isNight(fx.now, calendar: env.calendar)) ? .timeSensitive : .passive
        pushLA(&fx, alert: true)
        fx.list.append(.notify(OwnerNotice(visitId: v.snap.id, level: level, title: v.snap.headline, body: line)))
    }

    private mutating func setRole(_ role: VisitorRole, company: String?, _ fx: inout Effects) {
        mutate { v in
            v.snap.role = role
            if let company { v.snap.company = company }
        }
        refreshHeadline(&fx)
    }

    // MARK: Identity (owner-facing only)

    /// Perception's answer about the face. It changes only what the owner sees; the butler never says
    /// anything it learned from a face (fixed rule), and a household match never lowers the alert level.
    private mutating func onIdentity(_ f: IdentityFact, _ fx: inout Effects) {
        guard state.current != nil else { return }
        let label = IdentityText.label(for: f, calendar: env.calendar)
        mutate {
            $0.snap.identity = f
            $0.snap.identityLabel = label
        }
        refreshHeadline(&fx)
        pushLA(&fx, alert: false)
    }

    private mutating func setHeadline(_ h: String, _ fx: inout Effects) {
        mutate { $0.snap.headline = h }
    }

    /// Headline from evidence (§0.8.3): a carrier the visitor names is enough for 「配達員・{会社}」.
    private mutating func refreshHeadline(_ fx: inout Effects) {
        guard let v = state.current else { return }
        let company = v.snap.company
        let face = v.snap.identity
        let h: String
        switch v.snap.role {
        case .courier: h = company.map { "配達員・\($0)" } ?? "配達員らしき方"
        case .postal: h = "配達員・\(company ?? "郵便局")"
        case .sales: h = company.map { "営業・\($0)" } ?? "営業の方"
        case .neighbor: h = "ご近所の方"
        case .police: h = "警察の方"
        case .utility: h = "点検の方"
        case .household:
            if let f = face, f.kind == .household, let name = f.displayName {
                h = f.decision == .known ? "家族・\(name)" : "家族らしき方・\(name)"
            } else {
                h = "家族らしき方"
            }
        case .survey: h = "訪問の方"
        case .stranger, .unknown:
            if v.emergency {
                h = "緊急の可能性"
            } else if let f = face, f.decision != .new, let label = v.snap.identityLabel {
                switch f.kind {
                case .household?: h = f.decision == .known ? "家族・\(f.displayName ?? "")" : "家族らしき方・\(f.displayName ?? "")"
                case .courier?: h = "配達員らしき方" + (f.company.map { "・\($0)" } ?? "")
                default: h = label
                }
            } else {
                h = "来客"
            }
        }
        if h != v.snap.headline { mutate { $0.snap.headline = h } }
    }

    private mutating func setLine(_ line: String, _ fx: inout Effects, push: Bool = true) {
        mutate { $0.snap.line = line }
        if push { pushLA(&fx, alert: false) }
    }

    private mutating func requestShadow(turn: Int, _ fx: inout Effects) {
        guard let v = state.current else { return }
        fx.list.append(.requestTurn(turnRequest(turn: turn, shadow: true, hint: v.lastClassification?.intent ?? .unknown)))
    }

    private func turnRequest(turn: Int, shadow: Bool, hint: VisitorIntent) -> TurnRequest {
        let v = state.current!
        let bucket = env.rules.isNight(v.snap.pressedAt, calendar: env.calendar) ? "night" : "day"
        return TurnRequest(visitId: v.snap.id, turn: turn, shadow: shadow, transcript: v.transcript,
                           facts: VisitFacts(company: v.snap.company, purpose: v.snap.purpose, visitorName: v.snap.visitorName,
                                             messageForOwner: v.snap.message),
                           role: v.snap.role, flags: v.snap.flags, hint: hint, allowedActions: allowedActions(v), timeBucket: bucket)
    }

    private func allowedActions(_ v: VisitState) -> [ButlerAction] {
        var a: [ButlerAction] = [.takeMessage, .closeThanks, .answerNone, .emergencyGuidance, .escalate, .freeReply]
        if v.snap.flags.isEmpty { a.append(.requestOkihai) } else { a.append(.requestSignatureWait) }
        a += [.requestFuzaihyo, .askCompany, .refuseSales, .acceptCircular]
        return a
    }

    /// Push a Live Activity update reflecting the current visit.
    private mutating func pushLA(_ fx: inout Effects, kind: LAKind = .update, alert: Bool, activity: VisitActivity? = nil) {
        guard var v = state.current else { return }
        v.laSeq += 1
        if kind == .start { v.laStarted = true }
        state.current = v
        let act: VisitActivity
        switch v.stage {
        case .ownerTalking, .ownerAtDoor: act = .owner
        case .deciding: act = .thinking
        default: act = activity ?? .listening
        }
        var degraded = state.degraded
        if state.simulated && !degraded.contains(.simulated) { degraded.append(.simulated) }
        let ended = kind == .end
        let line = ended ? (v.snap.outcome?.phrase ?? v.snap.line) + (v.snap.ownerJoined && v.snap.outcome != .ownerHandled ? "（途中からあなた）" : "") : v.snap.line
        let content = VisitContentState(seq: v.laSeq, phase: ended ? .done : v.snap.phase, headline: v.snap.headline, line: line,
                                        roleSymbol: v.snap.role == .unknown ? "bell.fill" : v.snap.role.symbol,
                                        activity: ended ? .idle : act, canTakeOver: !ended && v.snap.floorDevice == nil,
                                        degraded: degraded, endedAt: ended ? fx.now : nil, outcome: ended ? v.snap.outcome : nil)
        fx.list.append(.liveActivity(LAUpdate(kind: kind, visitId: v.snap.id, startedAt: v.snap.pressedAt, state: content, alert: alert)))
    }

    public static func visitId(_ date: Date, _ calendar: Calendar, _ counter: Int) -> String {
        let c = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        return String(format: "v%04d%02d%02d-%02d%02d%02d-%d", c.year ?? 0, c.month ?? 0, c.day ?? 0,
                      c.hour ?? 0, c.minute ?? 0, c.second ?? 0, counter)
    }
}

/// Effect accumulator for one reduce call.
struct Effects {
    let now: Date
    var list: [VisitEffect] = []
}
