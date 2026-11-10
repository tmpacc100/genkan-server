import Foundation
import GenkanCore
import GenkanDevice

/// One talk block on the simulated door speaker.
public struct SpeakerBlock: Codable, Sendable {
    public var seq: UInt32
    public var receivedAt: Double
    public var playStart: Int
    public var count: Int
    public var cutAt: Int?
}

/// What the butler (or the owner, relayed) said, as annotated by genkand (test hooks).
public struct SpeakerSentence: Codable, Sendable {
    public var sentenceId: String
    public var lane: String
    public var text: String
    public var fromSeq: UInt32
    public var toSeq: UInt32
    public var charOffsets: [Int]
    public var heardChars: Int?
    public var audibleStart: Double?
    public var audibleEnd: Double?
    public var cut: Bool
}

/// The simulated D340's real-time core: a 16 kHz audio mixer (ambience, ding, visitor lines, speaker
/// playout with ~1 s device delay, echo into the mic), the scene renderer, and the ffmpeg publisher.
public final class SimEngine: @unchecked Sendable {
    public static let rate = 16000
    public static let tickSamples = 320                        // 20 ms
    public let renderer: SceneRenderer
    private let lock = NSLock()
    public var faults: SimFaults
    private var startedAt = DispatchTime.now().uptimeNanoseconds
    private(set) var sample = 0                                // samples elapsed since start
    private var ticks = 0
    private var voice: [(start: Int, pcm: [Int16])] = []        // visitor lines in the mic
    private var speaker: [SpeakerBlock] = []                   // scheduled butler playout
    private var speakerPCM: [UInt32: [Int16]] = [:]
    private var speakerEnd = 0
    private var dingUntil = 0
    private var dingStart = 0
    private var noiseState: Float = 0
    private var echoLine: [Float]
    private var echoIndex = 0
    private let audioOut: FileHandleWriter
    private let videoOut: FileHandleWriter
    public private(set) var sentences: [String: SpeakerSentence] = [:]
    public private(set) var sentenceOrder: [String] = []
    private var timer: DispatchSourceTimer?
    private let queue = DispatchQueue(label: "d340sim.engine", qos: .userInteractive)

    init(renderer: SceneRenderer, faults: SimFaults, audioOut: FileHandleWriter, videoOut: FileHandleWriter) {
        self.renderer = renderer
        self.faults = faults
        self.audioOut = audioOut
        self.videoOut = videoOut
        echoLine = [Float](repeating: 0, count: Self.rate)
    }

    public var nowSeconds: Double { Double(DispatchTime.now().uptimeNanoseconds - startedAt) / 1e9 }
    public var nowSample: Int { lock.withLock { sample } }

    public func start() {
        startedAt = DispatchTime.now().uptimeNanoseconds
        let t = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
        t.schedule(deadline: .now(), repeating: .milliseconds(10), leeway: .milliseconds(1))
        t.setEventHandler { [weak self] in self?.tick() }
        timer = t
        t.resume()
    }

    public func stop() { timer?.cancel() }

    /// Produce every 20 ms audio chunk that is due; render a video frame every 100 ms.
    /// Audio is the clock: it must never fall behind real time, or visitors hear the butler late. Video is
    /// rendered at most once per tick and repeated when catching up (a slow render costs frames, not time).
    private func tick() {
        let due = Int(nowSeconds * Double(Self.rate)) / Self.tickSamples
        var frame: Data?
        while ticks < due {
            ticks += 1
            let chunk = mixChunk()
            audioOut.write(chunk)
            if ticks % 5 == 0 {
                if frame == nil { frame = renderer.render(at: nowSeconds, wall: Date()) }
                if let frame { videoOut.write(frame) }
            }
        }
    }

    private func mixChunk() -> Data {
        lock.lock()
        defer { lock.unlock() }
        var out = [Int16](repeating: 0, count: Self.tickSamples)
        let echoGain = faults.echo ? Float(pow(10, faults.echoGainDb / 20)) : 0
        for i in 0..<Self.tickSamples {
            let s = sample + i
            // Ambience: brown noise around -42 dBFS.
            noiseState = (noiseState + Float.random(in: -1...1) * 0.02) * 0.995
            var v = noiseState * 0.06
            // Doorbell ding at the press (two tones, 0.9 s).
            if s < dingUntil {
                let t = Double(s - dingStart) / Double(Self.rate)
                let f = t < 0.45 ? 1318.5 : 1046.5
                let env = Float(exp(-((t < 0.45 ? t : t - 0.45)) * 4)) * 0.25
                v += Float(sin(2 * .pi * f * t)) * env
            }
            // Visitor speech.
            for line in voice where s >= line.start && s < line.start + line.pcm.count {
                v += Float(line.pcm[s - line.start]) / 32768
            }
            // Door speaker output, heard back by the mic as echo.
            let spk = speakerSample(at: s)
            echoLine[echoIndex] = spk
            echoIndex = (echoIndex + 1) % echoLine.count
            let delayed = echoLine[(echoIndex + echoLine.count - Self.rate / 50) % echoLine.count]   // ~20 ms acoustic delay
            v += delayed * echoGain
            out[i] = Int16(max(-32767, min(32767, v * 32767)))
        }
        sample += Self.tickSamples
        voice.removeAll { $0.start + $0.pcm.count < sample }
        return out.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    /// Blocks are appended in playout order (`playStart` never decreases), so the block playing at `s`
    /// is found by binary search. A linear scan per sample made the mixer slower than real time once the
    /// speaker log grew, and the simulated visitor then heard the butler late.
    private func speakerSample(at s: Int) -> Float {
        var lo = 0, hi = speaker.count - 1, found = -1
        while lo <= hi {
            let mid = (lo + hi) / 2
            if speaker[mid].playStart <= s { found = mid; lo = mid + 1 } else { hi = mid - 1 }
        }
        guard found >= 0 else { return 0 }
        let b = speaker[found]
        guard s < b.playStart + b.count else { return 0 }
        if let cut = b.cutAt, s >= cut { return 0 }
        guard let pcm = speakerPCM[b.seq] else { return 0 }
        let i = s - b.playStart
        return i < pcm.count ? Float(pcm[i]) / 32768 : 0
    }

    // MARK: Inputs from the scenario and BCP

    public func ding() {
        lock.withLock {
            dingStart = sample
            dingUntil = sample + Self.rate * 9 / 10
        }
    }

    /// Queue a visitor line; returns its start and end in seconds of sim time.
    @discardableResult
    public func say(_ pcm: [Int16]) -> (start: Double, end: Double) {
        lock.withLock {
            let start = sample + Self.tickSamples
            voice.append((start, pcm))
            return (Double(start) / Double(Self.rate), Double(start + pcm.count) / Double(Self.rate))
        }
    }

    /// A talk block arrived: schedule playout ~1 s later, back to back with earlier blocks.
    public func receive(_ block: PCMBlock) {
        lock.withLock {
            let earliest = sample + faults.playoutMs * Self.rate / 1000
            let start = max(earliest, speakerEnd)
            speaker.append(SpeakerBlock(seq: block.seq, receivedAt: nowSeconds, playStart: start, count: block.samples.count))
            speakerPCM[block.seq] = block.samples
            speakerEnd = start + block.samples.count
            if speaker.count > 4000 {
                for b in speaker.prefix(1000) { speakerPCM[b.seq] = nil }
                speaker.removeFirst(1000)
            }
        }
    }

    /// TalkReset: drop unplayed audio at once. Returns the cut sample.
    @discardableResult
    public func resetSpeaker() -> Int {
        lock.withLock {
            let now = sample
            for i in speaker.indices where speaker[i].playStart + speaker[i].count > now && speaker[i].cutAt == nil {
                speaker[i].cutAt = max(now, speaker[i].playStart)
            }
            speakerEnd = now
            markCuts(at: now)
            // Blocks that never started playing are gone for good; dropping them keeps `speaker` sorted by
            // playStart for the mixer's binary search.
            for b in speaker where b.playStart >= now { speakerPCM[b.seq] = nil }
            speaker.removeAll { $0.playStart >= now }
            return now
        }
    }

    public func annotate(_ s: SpeakerSentence) {
        lock.withLock {
            if sentences[s.sentenceId] == nil { sentenceOrder.append(s.sentenceId) }
            sentences[s.sentenceId] = s
        }
    }

    private func markCuts(at now: Int) {
        for id in sentenceOrder.suffix(20) {
            guard var s = sentences[id], s.heardChars == nil else { continue }
            guard let first = speaker.first(where: { $0.seq == s.fromSeq }) else { continue }
            if first.playStart >= now {
                s.heardChars = 0
                s.cut = true
            } else if first.playStart + max(s.charOffsets.last ?? 0, 1) > now {
                let played = now - first.playStart
                let count = s.text.utf16.count
                var heard = 0
                for i in 0..<count where i + 1 < s.charOffsets.count && s.charOffsets[i + 1] <= played { heard = i + 1 }
                s.heardChars = heard
                s.cut = true
            }
            sentences[id] = s
        }
    }

    /// Seconds until the speaker goes quiet (0 when silent now).
    public var speakerBusyFor: Double {
        lock.withLock { max(0, Double(speakerEnd - sample) / Double(Self.rate)) }
    }

    /// Start and end sample of a sentence at the speaker (end shortened by a cut).
    private func window(_ s: SpeakerSentence) -> (start: Int, end: Int)? {
        guard let first = speaker.first(where: { $0.seq == s.fromSeq }) else { return nil }
        let length = max(s.charOffsets.last ?? 0, 1)
        var end = first.playStart + length
        for b in speaker where b.seq >= s.fromSeq && b.seq <= s.toSeq { if let c = b.cutAt { end = min(end, c) } }
        if s.cut, s.heardChars != nil, let last = speaker.last(where: { $0.seq >= s.fromSeq && $0.seq <= s.toSeq }) {
            end = min(end, last.cutAt ?? (last.playStart + last.count))
        }
        return (first.playStart, end)
    }

    /// Sentences whose audio has fully played, with the text the visitor heard (cut-aware).
    public func heardSentences(since: Double) -> [(lane: String, text: String, end: Double)] {
        lock.withLock {
            var out: [(String, String, Double)] = []
            for id in sentenceOrder {
                guard let s = sentences[id], let w = window(s) else { continue }
                let first = w.start
                let end = Double(w.end) / Double(Self.rate)
                guard Double(sample) / Double(Self.rate) >= end, end >= since else { continue }
                let heard = s.heardChars ?? s.text.utf16.count
                let text = String(s.text.utf16.prefix(heard)) ?? s.text
                out.append((s.lane, text, end))
                _ = first
            }
            return out
        }
    }

    /// The sentence audible right now and how much of it has played (for the Watch UI test).
    public func currentSentence() -> (id: String, text: String, fraction: Double)? {
        lock.withLock {
            for id in sentenceOrder.reversed() {
                guard let s = sentences[id], s.lane == "butler", !s.cut, let w = window(s) else { continue }
                let start = w.start, end = w.end
                if sample >= start && sample < end {
                    return (id, s.text, Double(sample - start) / Double(max(1, end - start)))
                }
            }
            return nil
        }
    }

    public func speakerLog() -> [SpeakerBlock] { lock.withLock { speaker } }
    public func sentenceLog() -> [SpeakerSentence] { lock.withLock { sentenceOrder.compactMap { sentences[$0] } } }

    /// Audible window of a sentence in sim seconds, once known.
    public func audibleWindow(_ s: SpeakerSentence) -> (Double, Double)? {
        lock.withLock {
            guard let w = window(s) else { return nil }
            return (Double(w.start) / Double(Self.rate), Double(w.end) / Double(Self.rate))
        }
    }
}

/// Non-blocking-ish writer for a pipe or FIFO on its own serial queue, dropping when backed up.
final class FileHandleWriter: @unchecked Sendable {
    private var handle: FileHandle?
    private let queue: DispatchQueue
    private let lock = NSLock()
    private var inFlight = 0
    private let maxInFlight: Int

    init(label: String, maxInFlight: Int) {
        queue = DispatchQueue(label: label, qos: .userInteractive)
        self.maxInFlight = maxInFlight
    }

    func attach(_ h: FileHandle?) { lock.withLock { handle = h } }

    func write(_ data: Data) {
        let ok = lock.withLock { () -> Bool in
            guard handle != nil, inFlight < maxInFlight else { return false }
            inFlight += 1
            return true
        }
        guard ok else { return }
        queue.async { [self] in
            let h = lock.withLock { handle }
            do { try h?.write(contentsOf: data) } catch { lock.withLock { handle = nil } }
            lock.withLock { inFlight -= 1 }
        }
    }
}
