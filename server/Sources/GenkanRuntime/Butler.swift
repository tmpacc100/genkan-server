import AVFoundation
import Foundation
import GenkanBrain
import GenkanCore
import GenkanDevice
import GenkanMedia
import GenkanMemory
import GenkanNotify
import GenkanPerception
import GenkanSpeech
import GenkanWire
import Tracing

/// Runs async work strictly in submission order (persistence, event fan-out, rendering).
final class SerialTasks: @unchecked Sendable {
    private var tail: Task<Void, Never>?
    private let lock = NSLock()

    func enqueue(_ op: @escaping @Sendable () async -> Void) {
        lock.withLock {
            let prev = tail
            tail = Task { await prev?.value; await op() }
        }
    }

    func drain() async { await lock.withLock { tail }?.value }
}

/// The running butler: feeds stamped inputs to the pure reducer, writes the event log, and executes the
/// effects against the device, the talk arbiter, Claude, memory and owner devices (design §5).
public actor Butler {
    public let config: GenkanConfig
    public let store: Store
    public let hub: EventHub
    public let barriers = Barriers()
    /// APNs delivery for devices not holding the event stream open; nil without `<var>/secrets/apns.json`.
    public let push: PushNotifier?
    let device: BCPDevice
    let arbiter: TalkArbiter
    let go2rtc: Go2RTC
    let perception: PerceptionService
    let brain: ButlerBrain
    let speech: SpeechRecognizerEngine
    let oracle: OracleEngine?
    let audio: DoorAudioReader?
    let clock = SystemClock()
    let echo = EchoGate()
    /// Monotonic time the recognizer's current segment began; the echo filter's recency window starts here.
    private var voiceStartedAt: Double?
    var reducer: VisitReducer
    var phrases: PhraseCache?
    private var timers: [TimerID: Task<Void, Never>] = [:]
    private var brainTasks: [Task<Void, Never>] = []
    private var commandResults: [String: CommandResult] = [:]
    private var lastEndedId: VisitID?
    /// Root span of the visit in progress (a no-op span unless genkand bootstrapped tracing; see VisitTrace).
    private var visitSpan: (any Span)?
    private var renderGeneration = 0
    private var monitors: [UUID: AsyncStream<Data>.Continuation] = [:]
    private var ownerClips: [String: [Int16]] = [:]
    private var pttDevice: [String: DeviceID] = [:]
    public private(set) var provider = "?"
    public private(set) var simulated = false
    public private(set) var degraded: [DegradedFlag] = []
    private let persistQ = SerialTasks()
    /// After-visit work (face learning, Claude summary up to 40 s) runs here so it never delays the next
    /// visit's ring, Live Activity or transcript on persistQ.
    private let closeQ = SerialTasks()
    private let renderQ = SerialTasks()
    private var started = false
    /// Can rings reach us? Down until the provider says hello (see `DoorLink`).
    private var doorLink = DoorLink(startingAt: Date())
    /// The owner's settings (voice, bell, quiet hours, retention, house notes), kept in `db/settings.json`.
    var ownerSettings = OwnerSettingsDTO()
    let clips: ClipRecorder
    let frameFeed: FrameFeed
    var lastPurge = Date.distantPast

    public init(config: GenkanConfig) throws {
        self.config = config
        let varURL = config.varURL
        for sub in ["db", "media", "run", "logs", "secrets"] {
            try FileManager.default.createDirectory(at: varURL.appending(path: sub), withIntermediateDirectories: true)
        }
        store = try Store(path: varURL.appending(path: "db/genkan.sqlite").path)
        hub = EventHub()
        device = BCPDevice(socketPath: config.url(config.bcpSocket).path, oracle: config.speech == "oracle")
        var tc = TalkArbiter.Config()
        tc.playout = config.playoutSeconds
        tc.annotate = config.testHooks
        arbiter = TalkArbiter(device: device, config: tc)
        go2rtc = Go2RTC(config: config)
        clips = ClipRecorder(ffmpeg: config.ffmpeg, rtsp: config.doorRTSP, mediaDir: varURL.appending(path: "media"))
        let g = go2rtc
        let feed = FrameFeed(ffmpeg: config.ffmpeg, rtsp: config.doorRTSP)
        frameFeed = feed
        perception = PerceptionService(config: config, feed: feed, frame: { await g.frame() })
        let transport: ClaudeTransport?
        switch config.brain {
        case "mock": transport = MockClaudeTransport(latency: 0.9)
        case "off": transport = nil
        default: transport = URLSessionClaudeTransport.loadKey().map { URLSessionClaudeTransport(apiKey: $0) }
        }
        brain = ButlerBrain(config: config.brainConfig, transport: transport, householdNames: config.rules.householdNames)
        if config.speech == "oracle" {
            let o = OracleEngine()
            oracle = o
            speech = o
            audio = nil
        } else {
            oracle = nil
            speech = DictationEngine()
            audio = DoorAudioReader(rtspURL: config.doorRTSP, ffmpeg: config.ffmpeg)
        }
        reducer = VisitReducer(state: HouseState(simulated: false), env: ReducerEnv(rules: config.rules))
        let secrets = varURL.appending(path: "secrets")
        if let settings = PushSettings.load(secretsDir: secrets) {
            do {
                let client = try APNsClient.make(settings: settings, secretsDir: secrets)
                push = PushNotifier(client: client, stateURL: varURL.appending(path: "db/push.json"),
                                    log: { FileHandle.standardError.write(Data("genkand: \($0)\n".utf8)) })
            } catch {
                FileHandle.standardError.write(Data("genkand: APNs key unreadable (\(error)); push is off\n".utf8))
                push = nil
            }
        } else {
            push = nil
        }
    }

    // MARK: Lifecycle

    public func start() async throws {
        guard !started else { return }
        started = true
        let s = store
        brain.onCall = { c in
            let json = try? JSONSerialization.jsonObject(with: c.request) as? [String: Any]
            let model = json?["model"] as? String ?? "?"
            let effort = (json?["output_config"] as? [String: Any])?["effort"] as? String ?? "?"
            let req = String(decoding: c.request, as: UTF8.self)
            Task { try? await s.recordBrainCall(visitId: c.visitId, role: c.role, model: model, effort: effort, request: req,
                                                 response: c.response, ttftMs: c.ttftMs, totalMs: c.totalMs, ok: c.ok, usage: c.usage,
                                                 firstSayMs: c.firstSayMs) }
        }
        // Read before the device starts, so a visit that begins during start-up is never mistaken for one.
        let orphans = (try? await store.openVisits()) ?? []
        OrphanSweeper.sweep(matching: "rtsp://genkan:.*door_ext -vn")
        OrphanSweeper.sweep(matching: clips.sweepPattern)
        OrphanSweeper.sweep(matching: frameFeed.sweepPattern)
        try go2rtc.start()
        loadSettings()
        await hub.setSoundSettings(ownerSettings)
        brain.houseNotes = ownerSettings.houseNotes
        applyAIReplies()
        let loud = config.profile == "live"
        let voice = ownerSettings.voiceId, rate = Voices.utteranceRate(ownerSettings.speechRate)
        let cache = await MainActor.run { PhraseCache(synth: SpeechSynth(doorLoud: loud), voice: voice, rate: rate) }
        phrases = cache
        if let saved = try? await store.latestRules(), saved.version >= config.rules.version {
            reducer.env.rules = saved.validatedOrDefault(config.rules)
        }
        let texts = TemplateCatalog(rules: rules).allSentences
        await cache.prewarm(texts)
        arbiter.start()
        device.start()
        try await speech.start()
        audio?.start()
        pump()
        startPerception()
        digestClock()
        Task { await self.learnHouseholdNames(); await self.purgeOldVisits(now: Date()) }
        let hub = self.hub
        if let push {
            log("push: APNs \(push.settings.production ? "production" : "sandbox"), channels \(push.settings.channels ? "on" : "off")")
            // One forwarder, in order: a Live Activity start always reaches APNs before its updates.
            let events = await hub.subscribe()
            Task {
                await push.prepare()
                for await e in events {
                    switch e {
                    case .liveActivity(let la): await push.handle(la)
                    case .summary(let s): await push.notify(title: "お出かけ中の来客", body: s.text, kind: "summary")
                    default: break
                    }
                }
            }
        }
        Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(15))
                guard let self else { return }
                await hub.publish(.health(await self.status()))
                await self.doorLinkTick()
            }
        }
        await recoverInterruptedVisits(orphans)
        if reducer.state.current == nil { setBusyMarker(false) }
    }

    // MARK: Restarts

    /// Visits left open by a crash or a restart (a deploy mid-visit) are closed as 「システム中断」 at start:
    /// the record gets an end time and an outcome, the apps and the Live Activity stop showing a visitor who
    /// is long gone. The conversation itself is not resumed (design §5.7's re-open is left for later).
    private func recoverInterruptedVisits(_ open: [VisitSnapshot]) async {
        for var snap in open {
            let last = (try? await store.lastEventWall(visitId: snap.id)) ?? nil
            let ended = max(snap.pressedAt, last ?? snap.pressedAt)
            snap.outcome = snap.outcome ?? .interrupted
            snap.endedAt = ended
            snap.phase = .done
            snap.line = snap.outcome?.phrase ?? snap.line
            snap.floorDevice = nil
            try? await store.upsert(snap, simulated: simulated, ownerAway: nil)
            await hub.publish(.visit(Self.dto(snap, simulated: simulated, degraded: [])))
            let content = VisitContentState(seq: 10_000, phase: .done, headline: snap.headline, line: snap.line,
                                            roleSymbol: snap.role == .unknown ? "bell.fill" : snap.role.symbol, activity: .idle,
                                            canTakeOver: false, degraded: [], endedAt: ended, outcome: snap.outcome)
            await hub.liveActivity(LAUpdate(kind: .end, visitId: snap.id, startedAt: snap.pressedAt, state: content, alert: false),
                                   now: Date())
            log("recovered interrupted visit \(snap.id) (pressed \(snap.pressedAt), last event \(ended))")
        }
    }

    /// `<var>/run/visit-active` exists while a visit is on, so a deploy can wait for the door to be idle.
    private func setBusyMarker(_ busy: Bool) {
        let url = config.varURL.appending(path: "run/visit-active")
        if busy {
            FileManager.default.createFile(atPath: url.path, contents: Data((reducer.state.current?.snap.id ?? "").utf8))
        } else {
            try? FileManager.default.removeItem(at: url)
        }
    }

    // MARK: Door link

    /// Wi-Fi signal and outages, kept 30 days, so a drop can be traced to a weak link (`genkanctl wifi`).
    private func recordLink(_ kind: String, _ value: Int) {
        let store = self.store, now = Date()
        persistQ.enqueue { try? await store.recordLinkSample(kind: kind, value: value, at: now) }
    }

    private func doorLinkDown() {
        if !doorLink.isDown { log("door link down") }
        doorLink.down(at: Date())
    }

    private func doorLinkUp() {
        let wasDown = doorLink.isDown
        let notice = doorLink.up(at: Date())
        if wasDown { log("door link up") }
        if let notice { notifyDoorLink(notice) }
    }

    private func doorLinkTick() {
        if let notice = doorLink.tick(at: Date()) { notifyDoorLink(notice) }
    }

    private func notifyDoorLink(_ notice: DoorLink.Notice) {
        let t = DoorLink.text(notice)
        log("door link notice: \(t.title)")
        guard let push else { return }
        Task { await push.notify(title: t.title, body: t.body, kind: "doorLink") }
    }

    /// Household portraits, then an empty-porch reference refreshed while nobody is at the door.
    private func startPerception() {
        let perception = self.perception, household = config.household, cfg = config
        Task { [weak self] in
            await perception.enrollHousehold(household, root: { cfg.url($0) })
            if await perception.available == false { self?.log("perception off (face model or gallery unavailable)") }
            while !Task.isCancelled {
                if let self, await self.isIdle { await perception.refreshReference() }
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    private var isIdle: Bool { reducer.state.current == nil && !reducer.state.personPresent }

    private func pump() {
        let device = self.device, arbiter = self.arbiter, speech = self.speech, echo = self.echo
        echo.onEstimate = { [weak self] lag, score, ok in Task { await self?.echoReturned(lag: lag, score: score, accepted: ok) } }
        Task.detached { [weak self] in
            for await e in device.events { await self?.deviceEvent(e) }
        }
        Task.detached { [weak self] in
            for await e in arbiter.events {
                switch e {
                case .fact(let f): await self?.input(.talk(f))
                case .audible(let start, let end, let pcm, let text):
                    echo.played(start: start, end: end, pcm: pcm, text: text)
                    await self?.audible(at: start, owner: text.isEmpty)
                }
            }
        }
        Task.detached { [weak self] in
            for await h in speech.heard {
                switch h {
                case .voiceStart:
                    await self?.markVoiceStart(Double(DispatchTime.now().uptimeNanoseconds) / 1e9)
                    await self?.input(.speech(.voiceStart))
                case .voiceEnd:
                    await self?.markVoiceEnd(Double(DispatchTime.now().uptimeNanoseconds) / 1e9)
                    await self?.input(.speech(.voiceEnd))
                case .volatile(let t): await self?.volatile(t)
                case .final(let t, let c): await self?.heardFinal(t, confidence: c)
                }
            }
        }
        if let audio {
            Task.detached { [weak self] in
                var clock = SampleClock()
                for await chunk in audio.chunks {
                    let t = clock.stamp(samples: chunk.count, arrival: Double(DispatchTime.now().uptimeNanoseconds) / 1e9)
                    echo.door(chunk, at: t)
                    speech.feed(chunk, gated: echo.gated(at: t))
                    await self?.fanOut(chunk)
                }
            }
        }
    }

    private func deviceEvent(_ e: DeviceEvent) {
        switch e {
        case .hello(let p, let sim, _, _):
            provider = p
            simulated = sim
            reducer.state.simulated = sim
            setDegraded(.voiceOff, false)
            doorLinkUp()
        case .deviceHealth(let online):
            if online { doorLinkUp() } else { doorLinkDown() }
            recordLink(online ? "online" : "offline", 0)
        case .wifiSignal(let signal):
            recordLink("wifi", signal)
        case .edge(let kind, let on):
            if kind == "press" { input(.press(on: on)) }
            if kind == "person" {
                input(.person(on: on))
                personEdge(on)
            }
        case .oracleSpeech(let kind, let text, let conf):
            oracle?.oracle(kind: kind, text: text, confidence: conf)
        case .disconnected:
            doorLinkDown()
            arbiter.handle(e)
        default:
            arbiter.handle(e)
        }
    }

    /// After the visitor walks out of view, look for a parcel once the scene has settled (design §6.5: person
    /// gone 3 s). If the visit has already ended, the record is updated instead.
    private func personEdge(_ on: Bool) {
        let perception = self.perception
        Task { await perception.setIdle(false) }
        guard !on, let visitId = reducer.state.current?.snap.id ?? (reducer.state.revisitLinkable ? lastEndedId : nil) else {
            if !on { Task { await perception.setIdle(true) } }
            return
        }
        let role = reducer.state.current?.snap.role ?? reducer.state.lastEnded?.role
        let courier = role == .courier || role == .postal
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(2600))
            let verdict = await perception.checkParcel(courier: courier)
            await perception.setIdle(true)
            guard let self, let verdict else { return }
            await self.parcelVerdict(verdict, visitId: visitId)
        }
    }

    private func parcelVerdict(_ v: ParcelDetector.Verdict, visitId: VisitID) {
        log(String(format: "parcel check for %@: left=%@ diff=%.1f label=%@ %.2f", visitId, v.left ? "yes" : "no", v.diff, v.label ?? "-", v.confidence))
        if reducer.state.current?.snap.id == visitId {
            input(.parcel(left: v.left))
            return
        }
        guard v.left else { return }
        let store = self.store, hub = self.hub
        persistQ.enqueue {
            try? await store.setParcel(visitId, true)
            if let dto = try? await store.visit(visitId, withUtterances: false) { await hub.publish(.visit(dto)) }
        }
    }

    private func setDegraded(_ f: DegradedFlag, _ on: Bool) {
        if on, !degraded.contains(f) { degraded.append(f) } else if !on { degraded.removeAll { $0 == f } }
    }

    /// Drop transcripts that are the butler's own words heard back through the door mic (research E8).
    private func markVoiceStart(_ t: Double) { voiceStartedAt = t }

    // MARK: Latency ledger (design §5.7)

    private var ledger = LatencyLedger()

    private func markVoiceEnd(_ t: Double) {
        if reducer.state.current != nil { ledger.visitorEnded(at: t) }
    }

    private func echoReturned(lag: Double, score: Float, accepted: Bool) {
        log(String(format: "echo %@ %.2f s after audible (corr %.2f)", accepted ? "returned" : "not found, best", lag, score))
        guard accepted else { return }
        recordHops([LatencyLedger.Hop(name: LatencyLedger.echoReturn, ms: Int((lag * 1000).rounded()))])
    }

    private func audible(at start: Double, owner: Bool) {
        recordHops(ledger.audible(at: start, owner: owner))
    }

    private func recordHops(_ hops: [LatencyLedger.Hop]) {
        guard !hops.isEmpty, let visitId = reducer.state.current?.snap.id ?? lastEndedId else { return }
        let store = self.store, now = clock.now, mono = clock.monotonicNanos
        for h in hops {
            log("ledger \(visitId): \(h.name) \(h.ms) ms")
            VisitTrace.hop(h, parent: visitSpan)
            guard let body = try? String(decoding: JSONEncoder().encode(h), as: UTF8.self) else { continue }
            persistQ.enqueue { try? await store.appendEvent(visitId: visitId, mono: mono, wall: now, kind: "ledger", body: body) }
        }
    }

    private func heardFinal(_ text: String, confidence: Double) {
        let heardFrom = voiceStartedAt
        voiceStartedAt = nil
        if echo.isEcho(text, now: Double(DispatchTime.now().uptimeNanoseconds) / 1e9, heardFrom: heardFrom) {
            log("echo dropped: \(text) (delay \(String(format: "%.2f", echo.delay)) s)")
            return
        }
        input(.speech(.final(text: text, confidence: confidence)))
    }

    private func volatile(_ t: String) {
        // Emergency words are acted on from volatile text too (§0.8.5).
        if RuleClassifier().classify(t).intent == .emergency, reducer.state.current?.emergency == false {
            input(.speech(.final(text: t, confidence: 0.8)))
        }
    }

    // MARK: Input → reducer → effects

    public func input(_ value: VisitInput) {
        let now = clock.now, mono = clock.monotonicNanos
        let before = reducer.state.current?.snap.id
        let fx = reducer.reduce(Stamped(value, wall: now, mono: mono))
        if let t = reducer.state.current?.transcript { lastTranscript = t }
        let visitId = reducer.state.current?.snap.id ?? before ?? lastEndedId
        if before == nil, let started = reducer.state.current?.snap.id { visitStarted(started) }
        let store = self.store
        if let body = try? String(decoding: JSONEncoder().encode(value), as: UTF8.self) {
            let effects = (try? String(decoding: JSONEncoder().encode(fx), as: UTF8.self)) ?? "[]"
            persistQ.enqueue {
                try? await store.appendEvent(visitId: visitId, mono: mono, wall: now, kind: "input", body: body)
                if fx.isEmpty == false { try? await store.appendEvent(visitId: visitId, mono: mono, wall: now, kind: "effects", body: effects) }
            }
        }
        for e in fx { execute(e, now: now) }
    }

    private func execute(_ e: VisitEffect, now: Date) {
        let store = self.store, hub = self.hub
        switch e {
        case .openTalk:
            break   // the arbiter opens on the first queued sentence
        case .closeTalk(let drain):
            arbiter.close(drain: drain)
        case .resetTalk(let reopen):
            arbiter.reset(reopen: reopen)
        case .speak(let sentences):
            let generation = renderGeneration
            let cache = phrases, arbiter = self.arbiter
            renderQ.enqueue { [weak self] in
                for s in sentences {
                    guard await self?.currentGeneration() == generation else { return }
                    if s.lane == .cue && s.text == "♪" {
                        arbiter.enqueue(s, Cue.twoTone())
                        continue
                    }
                    guard let cache, let r = try? await cache.sentence(s.text) else { continue }
                    guard await self?.currentGeneration() == generation else { return }
                    arbiter.enqueue(s, r)
                }
            }
        case .dropQueue(let mode):
            if mode != .skippable { renderGeneration += 1 }
            arbiter.drop(mode)
        case .requestTurn(let req):
            requestTurn(req)
        case .cancelBrain:
            for t in brainTasks { t.cancel() }
            brainTasks.removeAll()
        case .liveActivity(let u):
            persistQ.enqueue { await hub.liveActivity(u, now: now) }
        case .notify(let n):
            log("notice [\(n.level.rawValue)] \(n.title): \(n.body)")
        case .announce(let text):
            announce(text)
        case .persist(let snap):
            let dto = Self.dto(snap, simulated: simulated, degraded: degraded)
            persistQ.enqueue {
                // Presence is recorded with the visit for the digest only; it never reaches the reducer (§0.8.9).
                let away = (try? await store.presence(at: snap.pressedAt)).map { $0 == "away" }
                try? await store.upsert(snap, simulated: dto.simulated, ownerAway: away)
                await hub.publish(.visit(dto))
            }
        case .utterance(let rec):
            persistQ.enqueue {
                guard let id = try? await store.append(rec) else { return }
                await hub.publish(.utterance(UtteranceDTO(id: id, visitId: rec.visitId, speaker: rec.speaker, text: rec.text, at: rec.at)))
            }
        case .utteranceCut(let visitId, let sentenceId, let heard):
            persistQ.enqueue {
                try? await store.markCut(visitId: visitId, sentenceId: sentenceId, heardChars: heard)
                if let u = try? await store.utterance(visitId: visitId, sentenceId: sentenceId) { await hub.publish(.utterance(u)) }
            }
        case .utteranceDelivered(let visitId, let clip, let at):
            persistQ.enqueue {
                try? await store.markDelivered(visitId: visitId, sentenceId: clip, at: at)
                if let u = try? await store.utterance(visitId: visitId, sentenceId: clip) { await hub.publish(.utterance(u)) }
            }
        case .schedule(let id, let ms):
            timers[id]?.cancel()
            timers[id] = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(ms))
                guard !Task.isCancelled else { return }
                await self?.timerFired(id)
            }
        case .cancel(let id):
            timers[id]?.cancel()
            timers[id] = nil
        case .floor(let visitId, let device):
            persistQ.enqueue { await hub.publish(.floor(visitId: visitId, device: device)) }
        case .commandResult(let commandId, let result):
            commandResults[commandId] = result
        case .visitEnded(let snap):
            renderGeneration += 1   // a render still in flight belongs to the visit that just ended
            lastEndedId = snap.id
            clips.stop(visitId: snap.id)
            setBusyMarker(false)
            closeVisit(snap)
            applyPendingRules()
        }
    }

    private func currentGeneration() -> Int { renderGeneration }

    private func timerFired(_ id: TimerID) {
        timers[id] = nil
        input(.timer(id))
    }

    private func requestTurn(_ req: TurnRequest) {
        guard brain.available else {
            if !req.shadow { input(.brain(.miss(turn: req.turn, reason: "brain off"))) }
            return
        }
        let brain = self.brain, rules = self.rules
        let turn = req.turn
        // The first sentence is spoken as soon as it has streamed (shadow turns only collect facts).
        var early: (@Sendable (String) -> Void)?
        if !req.shadow {
            early = { @Sendable [weak self] (sentence: String) -> Void in
                _ = Task { await self?.input(.brain(.early(turn: turn, sentence: sentence))) }
            }
        }
        let earlyHandler = early
        let parent = VisitTrace.context(visitSpan)
        let task = Task { [weak self] in
            do {
                let d = try await withSpan("brain.turn", context: parent, ofKind: .client) { span in
                    span.attributes["genkan.shadow"] = req.shadow
                    return try await brain.decide(req, rules: rules, early: earlyHandler)
                }
                guard !Task.isCancelled else { return }
                await self?.input(.brain(req.shadow ? .facts(turn: req.turn, d.facts) : .decision(turn: req.turn, d)))
            } catch {
                guard !Task.isCancelled, !req.shadow else { return }
                await self?.input(.brain(.miss(turn: req.turn, reason: "\(error)")))
            }
        }
        brainTasks.append(task)
        brainTasks.removeAll { $0.isCancelled }
    }

    private func visitStarted(_ id: VisitID) {
        visitSpan?.end()
        visitSpan = VisitTrace.start(id)
        clips.start(visitId: id)
        setBusyMarker(true)
        ledger.visitStarted(at: Double(DispatchTime.now().uptimeNanoseconds) / 1e9)
        let perception = self.perception
        Task { [weak self] in
            await perception.setIdle(false)
            await perception.startVisit(id) { [weak self] fact in await self?.identified(fact, visitId: id) }
        }
        let go2rtc = self.go2rtc, store = self.store, dir = config.varURL.appending(path: "media/\(id)")
        Task {
            try? await Task.sleep(for: .milliseconds(400))
            guard let jpeg = await go2rtc.frame() else { return }
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try? jpeg.write(to: dir.appending(path: "thumb.jpg"))
            try? await store.setThumb(id)
        }
    }

    private func identified(_ fact: IdentityFact, visitId: VisitID) {
        guard reducer.state.current?.snap.id == visitId else { return }
        log(String(format: "identity for %@: %@ %@ score %.3f over %d frames", visitId, fact.decision.rawValue,
                   fact.identityId ?? "-", fact.score, fact.frames))
        input(.identity(fact))
    }

    /// After a visit: learn the face, summary (Claude, text only; deterministic fallback), full-text index, publish.
    private func closeVisit(_ snap: VisitSnapshot) {
        let store = self.store, hub = self.hub, brain = self.brain, perception = self.perception
        let transcript = lastTranscript
        let dto = Self.dto(snap, simulated: simulated, degraded: degraded)
        let span = visitSpan
        visitSpan = nil
        let parent = VisitTrace.context(span)
        closeQ.enqueue {
            defer { span?.end() }
            let face = await withSpan("perception.end_visit", context: parent) { _ in await perception.endVisit(snap) }
            try? await store.setIdentity(snap.id, identityId: face.identityId, label: face.label)
            if let p = snap.parcelLeft { try? await store.setParcel(snap.id, p) }
            // Claude sees the neutral line, never face-derived labels; the stored summary is reused in later
            // Claude requests (search), so its fallback is neutral too.
            let neutral = BrainText.line(snap)
            var summary = neutral
            if brain.available, let s = try? await withSpan("brain.summarize", context: parent, ofKind: .client, { _ in
                try await brain.summarize(transcript: transcript, quietLine: neutral, visitId: snap.id)
            }) {
                summary = s.summary
            }
            try? await store.setSummary(snap.id, summary)
            let document = ([snap.quietLine, snap.headline, snap.company ?? "", snap.purpose ?? "", snap.message ?? "", summary,
                             face.label ?? "", snap.parcelLeft == true ? "荷物 置き配 荷物あり" : ""]
                            + transcript.map(\.text)).joined(separator: " ")
            try? await store.index(visitId: snap.id, document: document)
            var updated = dto
            updated.summary = summary
            await hub.publish(.visit(updated))
        }
    }

    private var lastTranscript: [TranscriptLine] = []

    // MARK: House rules

    /// The rules in force (the owner's latest edit, else the config's).
    public var rules: HouseRules { pendingRules ?? reducer.env.rules }
    private var pendingRules: HouseRules?

    /// The owner changed the rules. New sentences are rendered before they can be needed; a visit in
    /// progress finishes under the rules it started with.
    public func updateRules(_ edit: HouseRules) async throws -> HouseRules {
        var r = try edit.validated()
        r.householdNames = rules.householdNames
        r.silencePromptSeconds = rules.silencePromptSeconds
        r.silenceCloseSeconds = rules.silenceCloseSeconds
        r.conversationCapSeconds = rules.conversationCapSeconds
        r.unresolvedTurnsToEscalate = rules.unresolvedTurnsToEscalate
        r.version = rules.version + 1
        if let cache = phrases { await cache.prewarm(TemplateCatalog(rules: r).allSentences) }
        try await store.saveRules(r)
        if reducer.state.current == nil { reducer.env.rules = r } else { pendingRules = r }
        log("house rules v\(r.version): 置き配=\(r.okihaiPlace) 回覧板=\(r.circularPlace) 待機=\(Int(r.exclusionWaitSeconds))s 営業お断り=\(r.refuseSales)")
        return r
    }

    private func applyPendingRules() {
        guard reducer.state.current == nil, let r = pendingRules else { return }
        reducer.env.rules = r
        pendingRules = nil
    }

    // MARK: Presence and the away digest

    private var digestSentFor: String?

    /// Owner presence from their devices. Coming home closes the away span and writes the digest.
    public func presenceChanged(_ state: String, source: String, at: Date = Date()) async {
        let store = self.store
        let previous = try? await store.presence(at: at)
        guard previous != state else { return }
        try? await store.recordPresence(state: state, source: source, at: at)
        guard previous == "away", state == "home",
              let span = (try? await store.awaySpans(from: at.addingTimeInterval(-36 * 3600), to: at))?.last else { return }
        await writeDigest(from: span.start, to: at)
    }

    private func writeDigest(from: Date, to: Date) async {
        digestSentFor = NightlySummary.dayKey(to)   // once per calendar day, whenever the span began
        guard let dto = try? await NightlySummary(butler: self).compose(from: from, to: to) else { return }
        log("away digest (\(dto.source)): \(dto.visitIds.count) visits")
        await hub.publish(.summary(dto))
    }

    /// 21:30 and the owner is still out: send what we have so far (once per day).
    private func digestClock() {
        Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                guard let self else { return }
                await self.digestTick(now: Date())
            }
        }
    }

    private func digestTick(now: Date) async {
        if now.timeIntervalSince(lastPurge) > 3600 { await purgeOldVisits(now: now) }
        backupIfDue(now: now)
        let c = Calendar.tokyo.dateComponents([.hour, .minute], from: now)
        guard (c.hour ?? 0) * 60 + (c.minute ?? 0) >= 21 * 60 + 30 else { return }
        let day = NightlySummary.dayKey(now)
        guard digestSentFor != day, (try? await store.presence(at: now)) == "away",
              let span = (try? await store.awaySpans(from: now.addingTimeInterval(-36 * 3600), to: now))?.last else { return }
        await writeDigest(from: span.start, to: now)
    }

    // MARK: Backups

    private var backupRunning = false

    /// Once a day, around 04:00 JST (or at once if the newest copy is over 26 h old): copy both databases.
    private func backupIfDue(now: Date) {
        guard !backupRunning else { return }
        let dir = config.varURL.appending(path: "backup")
        let age = DatabaseBackup.newest(in: dir).map { now.timeIntervalSince($0) } ?? .infinity
        let hour = Calendar.tokyo.component(.hour, from: now)
        guard age > 26 * 3600 || (hour == 4 && age > 20 * 3600) else { return }
        backupRunning = true
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian)
        f.timeZone = TimeZone(identifier: "Asia/Tokyo")
        f.dateFormat = "yyyyMMdd"
        let stamp = f.string(from: now)
        let dbs = ["db/genkan.sqlite", "db/faces.sqlite"].map { config.varURL.appending(path: $0) }
        Task.detached { [weak self] in
            var done: [String] = []
            for db in dbs where FileManager.default.fileExists(atPath: db.path) {
                do {
                    try DatabaseBackup.snapshot(db, into: dir, stamp: stamp)
                    done.append(db.lastPathComponent)
                } catch {
                    self?.log("backup of \(db.lastPathComponent) failed: \(error)")
                }
            }
            self?.log("backup \(stamp): \(done.joined(separator: ", "))")
            await self?.backupFinished()
        }
    }

    private func backupFinished() { backupRunning = false }

    // MARK: People

    /// 「この人を忘れる」: the face goes, the visits stay with their labels redacted.
    public func forgetPerson(_ id: String) async {
        let person = await perception.people().first { $0.id == id }
        await perception.forget(id)
        let store = self.store
        for v in (try? await store.visits(identityId: id)) ?? [] {
            // Every place the face-derived label went: identity column, headline/quiet line, search index.
            for label in [v.identityLabel, person?.displayName].compactMap({ $0 }) where !label.isEmpty {
                try? await store.redact(visitId: v.id, label, with: "（削除済み）")
            }
            try? await store.setIdentity(v.id, identityId: nil, label: "（削除済み）")
        }
    }

    /// The owner says who was at the door on a visit; household members learn door-camera exemplars this way.
    public func confirmIdentity(visitId: VisitID, personId: String) async -> Bool {
        guard await perception.confirm(visitId: visitId, as: personId) else { return false }
        let person = await perception.people().first { $0.id == personId }
        let label = person.map { $0.kind == "household" ? "家族・\($0.displayName)" : $0.displayName }
        try? await store.setIdentity(visitId, identityId: personId, label: label)
        if let dto = try? await store.visit(visitId, withUtterances: false) { await hub.publish(.visit(dto)) }
        return true
    }

    // MARK: Owner commands

    public func command(_ c: OwnerCommand, commandId: String) -> CommandResponse {
        if let r = commandResults[commandId] {
            return CommandResponse(result: r, visitId: reducer.state.current?.snap.id, floorDevice: reducer.state.current?.snap.floorDevice, at: clock.now)
        }
        input(.owner(c))
        let result = commandResults[commandId] ?? (reducer.state.current == nil ? .noVisit : .accepted)
        commandResults[commandId] = result
        return CommandResponse(result: result, visitId: reducer.state.current?.snap.id ?? lastEndedId,
                               floorDevice: reducer.state.current?.snap.floorDevice, at: clock.now)
    }

    public var currentVisitId: VisitID? { reducer.state.current?.snap.id }
    public var currentSnapshot: VisitSnapshot? { reducer.state.current?.snap }

    /// Push-to-talk audio from an owner device. Talking implies taking the floor.
    public func ownerAudio(device: DeviceID, clip: String, seq: Int, pcm: [Int16], final: Bool) -> CommandResult {
        guard let v = reducer.state.current else { return .noVisit }
        if v.snap.floorDevice != device {
            // The floor moved to another device mid-clip: this device stops being heard at the door.
            if ownerClips[clip] != nil {
                ownerClips[clip] = nil
                arbiter.ownerAudio(clip: "\(v.snap.id)-\(clip)", pcm: [], final: true)
                return .floorBusy
            }
            let id = "ptt-\(clip)-\(seq)"
            let r = command(.takeover(commandId: id, device: device, force: false), commandId: id).result
            guard r == .granted || r == .alreadyOwner else { return r }
        }
        if ownerClips[clip] == nil {
            ledger.ownerAudioStarted(at: Double(DispatchTime.now().uptimeNanoseconds) / 1e9)
            ownerClips[clip] = []
            pttDevice[clip] = device
            input(.owner(.pttStart(device: device)))
        }
        ownerClips[clip, default: []] += pcm
        arbiter.ownerAudio(clip: "\(v.snap.id)-\(clip)", pcm: pcm, final: final)
        if final {
            let samples = ownerClips.removeValue(forKey: clip) ?? []
            let arbiter = self.arbiter, visitClip = "\(v.snap.id)-\(clip)"
            input(.owner(.pttEnd(device: device)))
            Task { [weak self] in
                let text = await DictationEngine.transcribe(samples)
                let shown = text.isEmpty ? "（音声メッセージ）" : text
                arbiter.annotateOwnerClip(visitClip, text: shown)
                await self?.ownerSaid(shown, clip: visitClip)
            }
        }
        return .accepted
    }

    private func ownerSaid(_ text: String, clip: String) {
        guard reducer.state.current != nil else { return }
        input(.speech(.ownerFinal(text: text)))
    }

    // MARK: Door audio monitor (「聞く」)

    public func monitor() -> AsyncStream<Data> {
        let id = UUID()
        let (stream, cont) = AsyncStream.makeStream(of: Data.self, bufferingPolicy: .bufferingNewest(100))
        monitors[id] = cont
        cont.onTermination = { [weak self] _ in Task { await self?.removeMonitor(id) } }
        return stream
    }

    private func removeMonitor(_ id: UUID) { monitors[id] = nil }

    private func fanOut(_ chunk: [Int16]) {
        guard !monitors.isEmpty else { return }
        let data = chunk.withUnsafeBufferPointer { Data(buffer: $0) }
        for c in monitors.values { c.yield(data) }
    }

    // MARK: Status and helpers

    public func status() -> StatusDTO {
        var flags = degraded
        if !device.isConnected { flags.append(.voiceOff) }
        if simulated { flags.append(.simulated) }
        return StatusDTO(serverTime: clock.now, simulated: simulated, provider: provider, degraded: flags,
                         currentVisitId: reducer.state.current?.snap.id, version: "1.0")
    }

    static func dto(_ s: VisitSnapshot, simulated: Bool, degraded: [DegradedFlag]) -> VisitDTO {
        VisitDTO(id: s.id, pressedAt: s.pressedAt, endedAt: s.endedAt, role: s.role, company: s.company, purpose: s.purpose,
                 headline: s.headline, line: s.outcome?.phrase ?? s.line, phase: s.endedAt == nil ? s.phase : .done, outcome: s.outcome,
                 ownerJoined: s.ownerJoined, identityLabel: s.identityLabel, simulated: simulated, floorDevice: s.floorDevice,
                 degraded: degraded, parcelLeft: s.parcelLeft)
    }

    private func announce(_ text: String) {
        log("announce: \(text)")
        guard config.announce else { return }
        Task { @MainActor in
            let u = AVSpeechUtterance(string: text)
            u.voice = AVSpeechSynthesisVoice(identifier: Voices.butler)
            Announcer.synth.speak(u)
        }
    }

    nonisolated func log(_ s: String) {
        FileHandle.standardError.write(Data("genkand: \(s)\n".utf8))
    }
}

@MainActor
enum Announcer {
    static let synth = AVSpeechSynthesizer()
}
