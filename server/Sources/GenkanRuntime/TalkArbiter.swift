import Foundation
import GenkanCore
import GenkanDevice
import GenkanSpeech

/// What the arbiter reports back to the director (fed to the reducer as `TalkFact`s).
public enum ArbiterEvent: Sendable {
    case fact(TalkFact)
    /// Predicted audible window of something we played (echo gating and delay calibration).
    case audible(start: Double, end: Double, pcm: [Int16], text: String)
}

/// Owns the single talk slot (design §5.4). Paces blocks by wall clock with ≤0.25 s lead (research E5),
/// predicts when each sentence is audible at the door (device plays ~1 s behind), computes how much of a
/// cut sentence the visitor heard, closes idle sessions, and never bursts after a stall.
public final class TalkArbiter: @unchecked Sendable {
    public struct Config: Sendable {
        public var lead: Double = 0.25
        public var playout: Double = 1.0
        public var idleClose: Double = 5.0
        public var annotate: Bool = false
        public init() {}
    }

    private struct Item {
        var sentence: Sentence?
        var rendered: RenderedSentence?
        var ownerClip: String?
        var ownerPCM: [Int16] = []
        var ownerFinal = false
        /// When owner audio last arrived: a clip whose final chunk is lost is closed after 2 s of nothing,
        /// so it cannot block every later sentence.
        var ownerLastAudio = DispatchTime.now().uptimeNanoseconds
        var skipped = false
        var sentSamples = 0
        var firstSeq: UInt32?
        var lastSeq: UInt32?
        var audibleStart: Double?
        var lane: Lane { sentence?.lane ?? .relay }
        var totalSamples: Int { rendered?.pcm.count ?? ownerPCM.count }
        var id: String { sentence?.id ?? ownerClip ?? "?" }
    }

    private enum TalkState { case closed, opening, open, resetting }

    private let device: BCPDevice
    private var config: Config
    private let queue = DispatchQueue(label: "genkan.talk.pacer", qos: .userInteractive)
    private var timer: DispatchSourceTimer?
    private var state: TalkState = .closed
    private var session = 0
    private var format = TalkFormat()
    private var items: [Item] = []
    private var current: Item?
    private var seq: UInt32 = 0
    /// Start of the current paced run (seconds, monotonic) and blocks sent in it.
    private var runStart: Double?
    private var runBlocks = 0
    private var runAudibleStart: Double = 0
    private var lastAudibleEnd: Double = 0
    /// Predicted time the device finishes playing everything sent so far (it plays ~1 s behind, back to back).
    private var deviceBusyUntil: Double = 0
    private var windows: [(start: Double, end: Double)] = []
    private var continuation: AsyncStream<ArbiterEvent>.Continuation?
    public let events: AsyncStream<ArbiterEvent>

    public init(device: BCPDevice, config: Config = Config()) {
        self.device = device
        self.config = config
        var c: AsyncStream<ArbiterEvent>.Continuation?
        events = AsyncStream(bufferingPolicy: .unbounded) { c = $0 }
        continuation = c
    }

    private static func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 }

    public func start() {
        let t = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
        t.schedule(deadline: .now(), repeating: .milliseconds(16), leeway: .milliseconds(2))
        t.setEventHandler { [weak self] in self?.tick() }
        timer = t
        t.resume()
    }

    // MARK: Inputs from the director

    public func enqueue(_ sentence: Sentence, _ rendered: RenderedSentence) {
        queue.async { [self] in
            closeWhenIdle = false
            items.append(Item(sentence: sentence, rendered: rendered))
            ensureOpen()
        }
    }

    /// Owner push-to-talk audio (16 kHz s16le), appended to a clip item.
    public func ownerAudio(clip: String, pcm: [Int16], final: Bool) {
        queue.async { [self] in
            let t = DispatchTime.now().uptimeNanoseconds
            if current?.ownerClip == clip {
                current?.ownerPCM += pcm
                current?.ownerLastAudio = t
                if final { current?.ownerFinal = true }
            } else if let i = items.firstIndex(where: { $0.ownerClip == clip }) {
                items[i].ownerPCM += pcm
                items[i].ownerLastAudio = t
                if final { items[i].ownerFinal = true }
            } else {
                // Owner audio jumps ahead of queued butler speech: the floor is the owner's.
                let item = Item(sentence: nil, rendered: nil, ownerClip: clip, ownerPCM: pcm, ownerFinal: final)
                items.insert(item, at: items.firstIndex(where: { $0.ownerClip == nil && $0.lane == .butler }) ?? items.endIndex)
            }
            ensureOpen()
        }
    }

    public func drop(_ mode: DropMode) {
        queue.async { [self] in
            switch mode {
            case .skippable:
                for i in items.indices where items[i].sentence?.skippable == true { items[i].skipped = true }
            case .bargeIn:
                // Stop sending the current sentence; what was sent will still play (no reset).
                if var cur = current, cur.ownerClip == nil {
                    let heard = cur.rendered?.charsHeard(afterSamples: cur.sentSamples) ?? 0
                    emit(.fact(.cut(sentenceId: cur.id, heardChars: heard)))
                    cur.skipped = true
                    current = nil
                    finishRun()
                }
                for item in items where item.ownerClip == nil { emit(.fact(.cut(sentenceId: item.id, heardChars: 0))) }
                items.removeAll { $0.ownerClip == nil }
            case .all:
                cutCurrent(reset: true)
                for item in items where item.ownerClip == nil { emit(.fact(.cut(sentenceId: item.id, heardChars: 0))) }
                items.removeAll { $0.ownerClip == nil }
            }
        }
    }

    /// TalkReset (drops the device buffer) with an optional reopen on the same connection.
    public func reset(reopen: Bool) {
        queue.async { [self] in
            guard state == .open || state == .opening else {
                if reopen { ensureOpen(force: true) }
                return
            }
            state = .resetting
            deviceBusyUntil = Self.now()
            device.resetTalk(session: session, reopen: reopen)
            if !reopen { state = .closed }
        }
    }

    /// End of a visit. Nothing queued for this visit may play in the next one: unsent sentences are
    /// dropped (reported as cut with nothing heard). A drained close lets the sentence already playing
    /// finish, then closes; a hard close stops at once.
    public func close(drain: Bool) {
        queue.async { [self] in
            for item in items where item.ownerClip == nil { emit(.fact(.cut(sentenceId: item.id, heardChars: 0))) }
            items.removeAll()
            if drain, current != nil, state == .open {
                closeWhenIdle = true
                return
            }
            if !drain, current != nil { cutCurrent(reset: false) }
            current = nil
            guard state != .closed else { return }
            device.closeTalk(session: session, drain: drain)
            state = .closed
            runStart = nil
        }
    }

    private var closeWhenIdle = false
    private var openingSince: Double = 0

    /// Device events relevant to talk.
    public func handle(_ e: DeviceEvent) {
        queue.async { [self] in
            switch e {
            case .talkOpened(let s, let f):
                session = s
                format = f
                state = .open
                runStart = nil
                emit(.fact(.opened))
            case .talkOpenFailed(let reason):
                state = .closed
                items.removeAll()
                emit(.fact(reason == "busy" ? .busy : .failed(reason)))
            case .talkReady(let s):
                session = s
                state = .open
                runStart = nil
                emit(.fact(.ready))
            case .talkResetDone:
                break
            case .talkClosed(let closed):
                // A late close of an older session must not close the one opened since.
                if closed == session && state != .opening { state = .closed }
            case .disconnected:
                state = .closed
                runStart = nil
            default:
                break
            }
        }
    }

    /// True while butler or owner audio is predicted to be audible at the door (echo gating, research E8).
    public func doorSpeakerAudible(at t: Double, margin: Double = 0.3) -> Bool {
        queue.sync { windows.contains { t >= $0.start - margin && t <= $0.end + margin } }
    }

    // MARK: Pacer

    private func ensureOpen(force: Bool = false) {
        if state == .closed || force {
            state = .opening
            openingSince = Self.now()
            device.openTalk()
        }
    }

    private func tick() {
        let now = Self.now()
        windows.removeAll { $0.end < now - 10 }
        // Idle close after the last audible sample + idleClose (E1).
        if closeWhenIdle, state == .open, current == nil, items.isEmpty {
            closeWhenIdle = false
            device.closeTalk(session: session, drain: true)
            state = .closed
            runStart = nil
            return
        }
        if state == .open, current == nil, items.isEmpty, now > lastAudibleEnd + config.idleClose, lastAudibleEnd > 0 {
            device.closeTalk(session: session, drain: true)
            state = .closed
            lastAudibleEnd = 0
            return
        }
        // A talk.open lost while the provider was away must not leave us 'opening' forever.
        if state == .opening, now - openingSince > 3 {
            state = .closed
            if !items.isEmpty || current != nil { ensureOpen() }
            return
        }
        guard state == .open else { return }
        if current == nil { advance(now) }
        guard var cur = current else { return }
        if cur.ownerClip != nil, !cur.ownerFinal,
           Double(DispatchTime.now().uptimeNanoseconds - cur.ownerLastAudio) / 1e9 > 2 {
            cur.ownerFinal = true
            current = cur
        }
        let blockDur = format.blockDuration
        while true {
            if runStart == nil {
                // Never run ahead of the device: if it is still playing earlier audio, send each block about
                // `playout` before it is due to be heard, so the buffer stays ~1 s deep (research E5).
                runBlocks = 0
                runAudibleStart = max(now + config.playout, deviceBusyUntil)
                runStart = runAudibleStart - config.playout + config.lead
            }
            let due = runStart! + Double(runBlocks) * blockDur - config.lead
            guard due <= now else { break }
            // Owner clips may still be streaming in: wait for more audio unless final.
            let remaining = cur.totalSamples - cur.sentSamples
            if remaining <= 0 {
                if cur.ownerClip != nil && !cur.ownerFinal { break }
                finish(cur)
                current = nil
                advance(now)
                guard let next = current else { finishRun(); return }
                cur = next
                continue
            }
            if remaining < format.samplesPerBlock && cur.ownerClip != nil && !cur.ownerFinal { break }
            let pcm = cur.rendered?.pcm ?? cur.ownerPCM
            let end = min(cur.sentSamples + format.samplesPerBlock, pcm.count)
            var samples = Array(pcm[cur.sentSamples..<end])
            if samples.count < format.samplesPerBlock { samples += [Int16](repeating: 0, count: format.samplesPerBlock - samples.count) }
            seq &+= 1
            device.send(PCMBlock(seq: seq, samples: samples))
            if cur.firstSeq == nil {
                cur.firstSeq = seq
                // Annotate up front with the planned block range so the simulator's speaker log (and the
                // acceptance tests' progress probe) know the sentence while it plays; a cut re-annotates.
                if config.annotate, let s = cur.sentence, cur.rendered != nil {
                    let blocks = (cur.totalSamples + format.samplesPerBlock - 1) / format.samplesPerBlock
                    device.annotate(session: session, sentenceId: s.id, lane: s.lane == .relay ? "owner" : "butler", text: s.text,
                                    fromSeq: seq, toSeq: seq &+ UInt32(max(0, blocks - 1)), charOffsets: cur.rendered?.charOffsets ?? [])
                }
                let audible = runAudibleStart + Double(runBlocks) * blockDur
                cur.audibleStart = audible
                // Register the whole predicted window now, so echo gating covers the sentence from its
                // first sample (the last block is only sent ~1 s before the sentence ends).
                let duration = Double(cur.totalSamples) / Double(format.sampleRate)
                if cur.rendered != nil {
                    windows.append((audible, audible + duration))
                    emit(.audible(start: audible, end: audible + duration, pcm: cur.rendered?.pcm ?? [], text: cur.sentence?.text ?? ""))
                }
                let id = cur.id
                if cur.sentence != nil {
                    after(audible - now) { self.emit(.fact(.sentenceStarted(id))) }
                }
            }
            cur.lastSeq = seq
            cur.sentSamples = end
            runBlocks += 1
            deviceBusyUntil = runAudibleStart + Double(runBlocks) * blockDur
            lastAudibleEnd = deviceBusyUntil
            current = cur
        }
        current = cur
    }

    /// Pick the next item, skipping dropped ones (a skipped sentence finishes without playing).
    private func advance(_ now: Double) {
        while !items.isEmpty {
            let next = items.removeFirst()
            if next.skipped, let id = next.sentence?.id {
                emit(.fact(.sentenceFinished(id)))
                continue
            }
            current = next
            return
        }
    }

    private func finish(_ item: Item) {
        let blockDur = format.blockDuration
        let start = item.audibleStart ?? (runAudibleStart + Double(runBlocks) * blockDur)
        let duration = Double(item.totalSamples) / Double(format.sampleRate)
        let end = start + duration
        if item.rendered == nil {
            // Owner clips stream in, so their window is only known once complete.
            windows.append((start, end))
            emit(.audible(start: start, end: end, pcm: item.ownerPCM, text: ""))
        }
        lastAudibleEnd = max(lastAudibleEnd, runAudibleStart + Double(runBlocks) * blockDur)
        let wait = end - Self.now()
        if let s = item.sentence {
            after(wait) { self.emit(.fact(.sentenceFinished(s.id))) }
        } else if let clip = item.ownerClip {
            after(wait) { self.emit(.fact(.ownerAudioPlayed(clip))) }
            pendingOwnerAnnotations[clip] = (item.firstSeq ?? 0, item.lastSeq ?? 0, item.totalSamples)
            flushOwnerAnnotation(clip)
        }
    }

    /// Owner clips are annotated once their transcript is known (test hooks).
    private var pendingOwnerAnnotations: [String: (UInt32, UInt32, Int)] = [:]

    private var ownerTexts: [String: String] = [:]

    /// The transcript and the last block of a clip can arrive in either order; annotate once both are known.
    public func annotateOwnerClip(_ clip: String, text: String) {
        queue.async { [self] in
            guard config.annotate else { return }
            ownerTexts[clip] = text
            flushOwnerAnnotation(clip)
        }
    }

    private func flushOwnerAnnotation(_ clip: String) {
        guard let text = ownerTexts[clip], let (a, b, n) = pendingOwnerAnnotations[clip] else { return }
        let count = text.utf16.count
        let offsets = (0...count).map { $0 * n / max(1, count) }
        device.annotate(session: session, sentenceId: clip, lane: "owner", text: text, fromSeq: a, toSeq: b, charOffsets: offsets)
        pendingOwnerAnnotations[clip] = nil
        ownerTexts[clip] = nil
    }

    private func cutCurrent(reset: Bool) {
        guard let cur = current else { return }
        let now = Self.now()
        var heard = 0
        if let start = cur.audibleStart, let r = cur.rendered {
            let played = Int(max(0, now - start) * Double(format.sampleRate))
            heard = r.charsHeard(afterSamples: min(played, cur.sentSamples))
        }
        if cur.sentence != nil {
            if config.annotate, let a = cur.firstSeq, let b = cur.lastSeq, let s = cur.sentence {
                device.annotate(session: session, sentenceId: s.id, lane: "butler", text: s.text, fromSeq: a, toSeq: b,
                                charOffsets: cur.rendered?.charOffsets ?? [])
            }
            emit(.fact(.cut(sentenceId: cur.id, heardChars: heard)))
        }
        if let start = cur.audibleStart {
            windows.append((start, now))
            let n = min(cur.sentSamples, Int(max(0, now - start) * Double(format.sampleRate)))
            emit(.audible(start: start, end: now, pcm: Array((cur.rendered?.pcm ?? cur.ownerPCM).prefix(n)), text: cur.sentence?.text ?? ""))
        }
        current = nil
        finishRun()
    }

    private func finishRun() {
        runStart = nil
    }

    private func after(_ seconds: Double, _ body: @escaping @Sendable () -> Void) {
        queue.asyncAfter(deadline: .now() + max(0, seconds), execute: body)
    }

    private func emit(_ e: ArbiterEvent) { continuation?.yield(e) }
}
