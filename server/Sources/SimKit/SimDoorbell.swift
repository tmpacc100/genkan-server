import Foundation
import GenkanCore
import GenkanDevice
import GenkanSpeech

/// The simulated D340: BCP provider (events, talk, speaker model), visitor scripts and the scene.
/// genkand cannot tell it from the real adapter except through `hello.simulated` (design §4).
public final class SimDoorbell: @unchecked Sendable {
    public struct Config: Sendable {
        public var bcpSocket: String
        public var rtspURL: String
        public var stillsDir: URL
        public var scenariosDir: URL
        public var workDir: URL
        public var ffmpeg: String
        public var oracleSpeech: Bool

        public init(bcpSocket: String, rtspURL: String, stillsDir: URL, scenariosDir: URL, workDir: URL,
                    ffmpeg: String = "/opt/homebrew/bin/ffmpeg", oracleSpeech: Bool = false) {
            self.bcpSocket = bcpSocket
            self.rtspURL = rtspURL
            self.stillsDir = stillsDir
            self.scenariosDir = scenariosDir
            self.workDir = workDir
            self.ffmpeg = ffmpeg
            self.oracleSpeech = oracleSpeech
        }
    }

    public let config: Config
    public let engine: SimEngine
    private let publisher: Publisher
    private let renderer: SceneRenderer
    private var listener: BCPListener?
    private let lock = NSLock()
    private var client: BCPConnection?
    private var subscribed = false
    private var oracle = false
    private var talkSession = 0
    private var talkOpen = false
    private var providerSeq = 0
    private var runner: Task<Void, Never>?
    public private(set) var scenarioId: String?
    public private(set) var stepIndex = 0
    public private(set) var log: [String] = []
    private var plate = "plate_day"

    public init(config: Config, faults: SimFaults = SimFaults()) {
        self.config = config
        renderer = SceneRenderer(stillsDir: config.stillsDir)
        publisher = Publisher(url: config.rtspURL, width: renderer.width, height: renderer.height, workDir: config.workDir, ffmpeg: config.ffmpeg)
        engine = SimEngine(renderer: renderer, faults: faults, audioOut: publisher.audio, videoOut: publisher.video)
        oracle = config.oracleSpeech
    }

    public func start() throws {
        renderer.setShot("plate_day", fade: 0, at: 0)
        publisher.start()
        engine.start()
        let l = try BCPListener(path: config.bcpSocket)
        listener = l
        l.start()
        Task { [weak self] in
            for await conn in l.connections { self?.accept(conn) }
        }
    }

    public func stop() {
        runner?.cancel()
        publisher.stop()
        engine.stop()
        listener?.cancel()
    }

    // MARK: BCP

    private func accept(_ conn: BCPConnection) {
        lock.withLock {
            client?.cancel()
            client = conn
            subscribed = false
            talkOpen = false
        }
        var hello = BCPMessage(type: "hello")
        hello.proto = 1
        hello.provider = "d340sim"
        hello.model = "Reolink Video Doorbell PoE (simulated)"
        hello.firmVer = "v3.0.0.7106_2609241883"
        hello.simulated = true
        hello.talk = TalkFormat(sampleRate: 16000, samplesPerBlock: 1025)
        conn.send(hello)
        Task { [weak self] in
            for await frame in conn.frames { self?.handle(frame, from: conn) }
            self?.lock.withLock { if self?.client === conn { self?.client = nil } }
        }
    }

    private func reply(_ m: BCPMessage, to id: Int?) {
        var m = m
        m.re = id
        lock.withLock { client }?.send(m)
    }

    private func emit(_ m: BCPMessage) { lock.withLock { client }?.send(m) }

    private func handle(_ frame: BCPFrame.Decoded, from conn: BCPConnection) {
        switch frame {
        case .block(let b):
            guard lock.withLock({ talkOpen }) else { return }
            engine.receive(b)
            let delay = Double(engine.faults.ackMedianMs) / 1000 * exp(Double.random(in: -0.35...0.35))
            DispatchQueue.global().asyncAfter(deadline: .now() + delay) { [weak self] in
                var ack = BCPMessage(type: "talk.ack")
                ack.seq = b.seq
                ack.rttMs = Int(delay * 1000)
                self?.emit(ack)
            }
        case .message(let m):
            switch m.type {
            case "subscribe":
                lock.withLock {
                    subscribed = true
                    if m.final == true { oracle = true }
                }
                var s = BCPMessage(type: "subscribed"); s.re = m.id
                emit(s)
            case "talk.open":
                let ms = engine.faults.talkConfigMs
                DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(ms)) { [weak self] in
                    guard let self else { return }
                    if self.engine.faults.talkBusy {
                        var e = BCPMessage(type: "talk.opened"); e.error = "busy"
                        self.reply(e, to: m.id)
                        return
                    }
                    let session = self.lock.withLock { self.talkSession += 1; self.talkOpen = true; return self.talkSession }
                    var r = BCPMessage(type: "talk.opened")
                    r.session = session
                    r.talk = TalkFormat()
                    self.reply(r, to: m.id)
                }
            case "talk.reset":
                let cut = engine.resetSpeaker()
                var r = BCPMessage(type: "talk.reset.done")
                r.acked = true
                r.cutSample = cut
                reply(r, to: m.id)
                if m.reopen == true {
                    DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(engine.faults.resetCostMs)) { [weak self] in
                        var ready = BCPMessage(type: "talk.ready")
                        ready.session = m.session
                        ready.talk = TalkFormat()
                        self?.emit(ready)
                    }
                } else {
                    lock.withLock { talkOpen = false }
                }
            case "talk.close":
                // A drained close waits for playout + 1.5 s (research E5); it applies only to the session it
                // names, so a newer session opened meanwhile stays open.
                let wait = m.drain == true ? engine.speakerBusyFor + 1.5 : 0
                let closing = m.session ?? lock.withLock { talkSession }
                DispatchQueue.global().asyncAfter(deadline: .now() + wait) { [weak self] in
                    guard let self else { return }
                    let current = self.lock.withLock { self.talkSession == closing }
                    guard current else { return }
                    if m.drain != true { self.engine.resetSpeaker() }
                    self.lock.withLock { self.talkOpen = false }
                    var r = BCPMessage(type: "talk.closed")
                    r.acked = true
                    r.session = closing
                    self.reply(r, to: m.id)
                }
            case "talk.health":
                var r = BCPMessage(type: "talk.health")
                r.text = lock.withLock { talkOpen } ? "set" : "clear"
                reply(r, to: m.id)
            case "talk.annotate":
                guard let id = m.sentenceId, let text = m.text, let from = m.fromSeq, let to = m.toSeq else { return }
                engine.annotate(SpeakerSentence(sentenceId: id, lane: m.kind ?? "butler", text: text, fromSeq: from, toSeq: to,
                                                charOffsets: m.charSampleOffsets ?? [], heardChars: nil, cut: false))
            case "quickReply.play":
                reply(BCPMessage(type: "quickReply.played"), to: m.id)
            default:
                break
            }
        }
    }

    private func edge(_ kind: String, on: Bool) {
        let delay = Double(engine.faults.pushDelayMs) / 1000
        DispatchQueue.global().asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.lock.withLock({ self.subscribed }) else { return }
            var e = BCPMessage(type: "edge")
            e.kind = kind
            e.on = on
            e.providerSeq = self.lock.withLock { self.providerSeq += 1; return self.providerSeq }
            self.emit(e)
        }
    }

    // MARK: Scenarios

    public func availableScenarios() -> [String] {
        let files = (try? FileManager.default.contentsOfDirectory(atPath: config.scenariosDir.path)) ?? []
        return files.filter { $0.hasSuffix(".json") }.map { String($0.dropLast(5)) }.sorted()
    }

    /// Start a scenario; a running one is cancelled.
    public func ring(_ id: String) throws {
        let scenario = try Scenario.load(config.scenariosDir.appending(path: "\(id).json"))
        runner?.cancel()
        lock.withLock {
            scenarioId = id
            stepIndex = 0
            log.removeAll()
        }
        plate = renderer.plateName(scenario.plate)
        renderer.setShot(plate, fade: 0.4, at: engine.nowSeconds)
        runner = Task { [weak self] in
            guard let self else { return }
            let actor = VisitorActor(sim: self, scenario: scenario)
            await actor.run()
            self.lock.withLock { self.scenarioId = nil }
        }
    }

    // Called by the visitor actor.
    func show(_ name: String, fade: Double) {
        let still = name == "plate" ? plate : name
        renderer.setShot(still, fade: fade, at: engine.nowSeconds)
        note("shot \(still)")
    }

    func person(_ on: Bool) {
        note("person \(on)")
        edge("person", on: on)
    }

    func press() {
        note("press")
        engine.ding()
        edge("press", on: true)
        DispatchQueue.global().asyncAfter(deadline: .now() + 15) { [weak self] in self?.edge("press", on: false) }
    }

    /// Play a visitor line and, in oracle mode, report it as text with realistic STT timing.
    func speak(_ text: String, pcm: [Int16]) {
        note("say \(text)")
        let (start, end) = engine.say(pcm)
        guard lock.withLock({ oracle }) else { return }
        let mic = Double(engine.faults.micPipelineMs) / 1000
        let startDelay = max(0, start - engine.nowSeconds) + mic + 0.3
        let finalDelay = max(0, end - engine.nowSeconds) + mic + 0.7
        DispatchQueue.global().asyncAfter(deadline: .now() + startDelay) { [weak self] in
            var m = BCPMessage(type: "sim.speech"); m.kind = "start"
            self?.emit(m)
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + finalDelay) { [weak self] in
            var m = BCPMessage(type: "sim.speech"); m.kind = "final"; m.text = text; m.confidence = 1; m.final = true
            self?.emit(m)
        }
    }

    func note(_ s: String) {
        lock.withLock {
            log.append(String(format: "%7.2f %@", engine.nowSeconds, s))
            if log.count > 500 { log.removeFirst(100) }
        }
        FileHandle.standardError.write(Data("d340sim: \(s)\n".utf8))
    }

    func setStep(_ i: Int) { lock.withLock { stepIndex = i } }
}

/// Executes one scenario script against the simulated door.
final class VisitorActor: @unchecked Sendable {
    let sim: SimDoorbell
    let scenario: Scenario
    private var rendered: [String: [Int16]] = [:]
    private var listenSince: Double = 0

    init(sim: SimDoorbell, scenario: Scenario) {
        self.sim = sim
        self.scenario = scenario
    }

    func run() async {
        await prerender(scenario.steps)
        listenSince = sim.engine.nowSeconds
        await run(scenario.steps)
        sim.note("scenario \(scenario.id) done")
    }

    private func prerender(_ steps: [Scenario.Step]) async {
        for s in steps {
            if let text = s.say { await render(text, by: s.by) }
            for b in s.listen ?? [] { await prerender(b.then) }
            await prerender(s.otherwise ?? [])
        }
    }

    @discardableResult
    private func render(_ text: String, by: String?) async -> [Int16] {
        let key = "\(by ?? "")|\(text)"
        if let hit = rendered[key] { return hit }
        let member = by.flatMap { scenario.cast[$0] }
        let voice = member?.voice ?? Voices.otoya
        let rate = member?.rate ?? 0.5, pitch = member?.pitch ?? 1.0
        let pcm = (try? await Task { @MainActor in
            try await SpeechSynth.shared.render(text, voice: voice, rate: rate, pitch: pitch)
        }.value)?.pcm ?? []
        rendered[key] = pcm
        return pcm
    }

    private func run(_ steps: [Scenario.Step]) async {
        for (i, step) in steps.enumerated() {
            if Task.isCancelled { return }
            sim.setStep(i)
            if step.end == true { return }
            if let w = step.wait { try? await Task.sleep(for: .seconds(w)) }
            if let shot = step.shot { sim.show(resolve(shot), fade: step.fade ?? 0.6) }
            if let p = step.person { sim.person(p) }
            if step.press == true { sim.press() }
            if let ms = step.waitSilence { await waitSilence(ms: ms, timeout: step.timeout ?? 15) }
            if let text = step.say {
                let pcm = await render(text, by: step.by)
                sim.speak(text, pcm: pcm)
                try? await Task.sleep(for: .seconds(Double(pcm.count) / 16000))
                listenSince = sim.engine.nowSeconds
            }
            if let branches = step.listen {
                if let chosen = await listen(branches, within: step.within ?? 15) {
                    await run(chosen.then)
                } else {
                    await run(step.otherwise ?? [])
                }
            }
        }
    }

    private func resolve(_ shot: String) -> String {
        guard shot != "plate", shot != "parcel" else { return shot == "parcel" ? "parcel_porch_day" : shot }
        let parts = shot.split(separator: ".", maxSplits: 1).map(String.init)
        if parts.count == 2, let member = scenario.cast[parts[0]], let still = member.stills[parts[1]] { return still }
        return shot
    }

    private func waitSilence(ms: Int, timeout: Double) async {
        let deadline = sim.engine.nowSeconds + timeout
        var quietSince: Double?
        while sim.engine.nowSeconds < deadline {
            if Task.isCancelled { return }
            if sim.engine.speakerBusyFor <= 0 {
                quietSince = quietSince ?? sim.engine.nowSeconds
                if sim.engine.nowSeconds - (quietSince ?? 0) >= Double(ms) / 1000 { return }
            } else {
                quietSince = nil
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    /// Wait for words from the door speaker (oracle hearing: annotated text, truncated at a cut).
    private func listen(_ branches: [Scenario.Branch], within: Double) async -> Scenario.Branch? {
        let deadline = sim.engine.nowSeconds + within
        while sim.engine.nowSeconds < deadline {
            if Task.isCancelled { return nil }
            let heard = sim.engine.heardSentences(since: listenSince)
            for b in branches {
                for h in heard where (b.from == nil || b.from == h.lane) && b.heard.contains(where: { h.text.contains($0) }) {
                    listenSince = h.end + 0.01
                    sim.note("heard [\(h.lane)] \(h.text)")
                    return b
                }
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return nil
    }
}
