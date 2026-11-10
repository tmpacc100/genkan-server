import Foundation

/// Echo handling for a doorbell without acoustic echo cancellation (research E8, design §7.6).
///
/// 1. Delay calibration: the energy envelope of every sentence we played is cross-correlated with the door
///    microphone's envelope to learn how late our own voice comes back (device playout + acoustics + the
///    RTSP/AAC path). The estimate is the median of recent measurements.
/// 2. Gating: door audio whose door-time falls inside a predicted audible window is withheld from the VAD
///    and the recognizer (replaced by silence).
/// 3. Text filter: a transcript that closely matches something the butler said in the last 20 s is echo.
/// Timestamps for door-mic chunks. ffmpeg's pipe delivers several 20 ms chunks at once, so arrival time
/// would stamp them all alike and flatten the envelope the echo calibration correlates. The clock advances by
/// each chunk's duration and re-anchors to arrival time when they drift apart (a stall or a restart).
public struct SampleClock: Sendable {
    public var sampleRate: Double
    public var maxDrift: Double
    private var t: Double?

    public init(sampleRate: Double = 16000, maxDrift: Double = 0.3) {
        self.sampleRate = sampleRate
        self.maxDrift = maxDrift
    }

    /// The start time of a chunk of `samples` that arrived at `arrival`.
    public mutating func stamp(samples: Int, arrival: Double) -> Double {
        let duration = Double(samples) / sampleRate
        // Arrival is when the chunk's last sample is in hand, so its start is about one chunk earlier.
        let expected = arrival - duration
        if let t, abs(t - expected) <= maxDrift {
            self.t = t + duration
            return t
        }
        t = expected + duration
        return expected
    }
}

public final class EchoGate: @unchecked Sendable {
    private let lock = NSLock()
    private var door: [(t: Double, e: Float)] = []          // 20 ms door-mic envelope, monotonic seconds
    private var windows: [(start: Double, end: Double)] = []
    private var estimates: [Double] = []
    /// Extra delay between a sample being audible at the door and reaching our recognizer.
    public private(set) var delay: Double
    private var recentButler: [(t: Double, end: Double, text: String)] = []

    /// Each accepted calibration: how late (s) our own voice came back after its predicted audible start,
    /// and the envelope correlation. Logged to the latency ledger: the data the echo canceller and the
    /// full-duplex call lane are tuned from.
    public var onEstimate: (@Sendable (_ lag: Double, _ score: Float, _ accepted: Bool) -> Void)?

    public init(initialDelay: Double = 0.35) { delay = initialDelay }

    /// A 20 ms chunk arrived from the door microphone at monotonic time `t`.
    public func door(_ chunk: [Int16], at t: Double) {
        var sum: Float = 0
        for s in chunk { let f = Float(s) / 32768; sum += f * f }
        lock.withLock {
            door.append((t, (sum / Float(max(1, chunk.count))).squareRoot()))
            if door.count > 1500 { door.removeFirst(door.count - 1500) }
        }
    }

    /// True when the chunk received at `t` is (probably) our own voice coming back.
    public func gated(at t: Double, margin: Double = 0.25) -> Bool {
        lock.withLock {
            let doorTime = t - delay
            return windows.contains { doorTime >= $0.start - margin && doorTime <= $0.end + margin }
        }
    }

    /// A sentence was (predicted) audible at the door from `start` to `end`; `pcm` is what we sent.
    public func played(start: Double, end: Double, pcm: [Int16], text: String, sampleRate: Int = 16000) {
        lock.withLock {
            windows.append((start, end))
            windows.removeAll { $0.end < start - 30 }
            if !text.isEmpty && text != "♪" { recentButler.append((start, end, text)) }
            recentButler.removeAll { $0.t < start - 25 }
        }
        // Calibrate once the echo has had time to arrive (up to 3 s late).
        let envelope = Self.envelope(pcm, frame: sampleRate / 50)
        guard envelope.count >= 20 else { return }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + max(0, end - Self.now()) + 4.2) { [weak self] in
            self?.calibrate(start: start, sent: envelope)
        }
    }

    private func calibrate(start: Double, sent: [Float]) {
        let samples = lock.withLock { door.filter { $0.t >= start - 0.2 && $0.t <= start + Double(sent.count) * 0.02 + 4.2 } }
        guard samples.count > sent.count else {
            onEstimate?(-1, 0, false)
            return
        }
        let base = samples[0].t
        var grid = [Float](repeating: 0, count: Int((samples.last!.t - base) / 0.02) + 2)
        for s in samples { let i = Int((s.t - base) / 0.02); if i < grid.count { grid[i] = max(grid[i], s.e) } }
        let sentMean = sent.reduce(0, +) / Float(sent.count)
        let sentC = sent.map { $0 - sentMean }
        var best = (lag: 0.0, score: Float(-1))
        for lagFrames in 0...150 {                                        // 0 … 3 s after the predicted start
            let offset = Int((start - base) / 0.02) + lagFrames
            guard offset >= 0, offset + sent.count <= grid.count else { break }
            let slice = Array(grid[offset..<(offset + sent.count)])
            let m = slice.reduce(0, +) / Float(slice.count)
            var num: Float = 0, da: Float = 0, db: Float = 0
            for i in 0..<sent.count {
                let a = sentC[i], b = slice[i] - m
                num += a * b; da += a * a; db += b * b
            }
            let score = num / max(1e-9, (da * db).squareRoot())
            if score > best.score { best = (Double(lagFrames) * 0.02, score) }
        }
        onEstimate?(best.lag, best.score, best.score > 0.6)
        guard best.score > 0.6 else { return }
        lock.withLock {
            estimates.append(best.lag)
            if estimates.count > 7 { estimates.removeFirst() }
            delay = estimates.sorted()[estimates.count / 2]
        }
    }

    /// True when a transcript is most likely the butler's own words heard back.
    /// `heardFrom` is when the recognizer's segment began (its voice start). The final transcript only lands
    /// after the speaker stops plus endpointing, often more than 4 s after our sentence ended, so the
    /// recency window is measured from where the heard audio began, not from when the text arrived.
    public func isEcho(_ text: String, now: Double, heardFrom: Double? = nil) -> Bool {
        // Only butler audio that was still playing a few seconds ago can come back as echo; a visitor who
        // repeats the butler's words later (「不在票を入れておきます」) is a real reply.
        let from = min(now, heardFrom ?? now)
        let recent = lock.withLock { recentButler.filter { from - $0.end < 4 } }
        let a = Self.bigrams(text)
        guard !a.isEmpty else { return false }
        for r in recent {
            let b = Self.bigrams(r.text)
            let common = a.intersection(b).count
            // Echo transcripts are fragments of a butler sentence: nearly every bigram is the butler's own.
            if Double(common) / Double(a.count) >= 0.85 { return true }
        }
        return false
    }

    static func bigrams(_ s: String) -> Set<String> {
        let folded = (s.applyingTransform(.hiraganaToKatakana, reverse: true) ?? s).filter { !"。、？！?!・ 　『』「」（）()…".contains($0) }
        let chars = Array(folded)
        guard chars.count >= 2 else { return chars.isEmpty ? [] : [String(chars)] }
        return Set((0..<(chars.count - 1)).map { String(chars[$0...$0 + 1]) })
    }

    static func envelope(_ pcm: [Int16], frame: Int) -> [Float] {
        stride(from: 0, to: pcm.count - frame, by: frame).map { i in
            var sum: Float = 0
            for s in pcm[i..<(i + frame)] { let f = Float(s) / 32768; sum += f * f }
            return (sum / Float(frame)).squareRoot()
        }
    }

    static func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 }
}
