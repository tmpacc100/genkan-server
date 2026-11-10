import AVFoundation
import Foundation

/// A sentence rendered to talk-ready PCM, with the sample offset of every UTF-16 character boundary so a
/// takeover cut can be mapped to "how much the visitor heard" (design §5.5).
public struct RenderedSentence: Sendable, Equatable {
    public var text: String
    public var sampleRate: Int
    public var pcm: [Int16]
    /// `charOffsets[i]` = first sample of UTF-16 index i; count = text.utf16.count + 1.
    public var charOffsets: [Int]

    public init(text: String, sampleRate: Int, pcm: [Int16], charOffsets: [Int]) {
        self.text = text
        self.sampleRate = sampleRate
        self.pcm = pcm
        self.charOffsets = charOffsets
    }

    public var duration: Double { Double(pcm.count) / Double(sampleRate) }

    /// Number of characters fully played once `samples` samples were audible.
    public func charsHeard(afterSamples samples: Int) -> Int {
        guard samples > 0 else { return 0 }
        let count = text.utf16.count
        var heard = 0
        for i in 0..<count where charOffsets[i + 1] <= samples { heard = i + 1 }
        return heard
    }
}

public enum SynthError: Error, Sendable { case voiceMissing(String), renderFailed }

/// Japanese voice identifiers (research §12.3). Neural voices are invisible to ad-hoc-signed binaries.
public enum Voices {
    public static let butler = "com.apple.voice.enhanced.ja-JP.Kyoko"
    public static let butlerFallback = "com.apple.voice.compact.ja-JP.Kyoko"
    public static let otoya = "com.apple.voice.enhanced.ja-JP.Otoya"
    public static func eloquence(_ name: String) -> String { "com.apple.eloquence.ja-JP.\(name)" }

    public static func available(_ id: String) -> Bool { AVSpeechSynthesisVoice(identifier: id) != nil }

    /// Japanese voices installed on this Mac, best quality first.
    public static func japanese() -> [(id: String, name: String, quality: String)] {
        AVSpeechSynthesisVoice.speechVoices()
            .filter { $0.language == "ja-JP" }
            .sorted { ($0.quality.rawValue, $0.name) > ($1.quality.rawValue, $1.name) }
            .map { v in
                let q = switch v.quality {
                case .premium: "プレミアム"
                case .enhanced: "高品質"
                default: "標準"
                }
                return (v.identifier, v.name, q)
            }
    }

    /// AVSpeechUtterance rate for an owner pace multiplier (0.8 … 1.2).
    public static func utteranceRate(_ multiplier: Double) -> Float {
        Float(0.5 * min(1.2, max(0.8, multiplier)))
    }

    /// 16-bit mono WAV around talk-rate PCM (previews for the owner's phone).
    public static func wav(_ pcm: [Int16], rate: Int) -> Data {
        var d = Data()
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        let bytes = UInt32(pcm.count * 2)
        d.append(contentsOf: Array("RIFF".utf8)); u32(36 + bytes); d.append(contentsOf: Array("WAVE".utf8))
        d.append(contentsOf: Array("fmt ".utf8)); u32(16); u16(1); u16(1); u32(UInt32(rate)); u32(UInt32(rate * 2)); u16(2); u16(16)
        d.append(contentsOf: Array("data".utf8)); u32(bytes)
        pcm.withUnsafeBytes { d.append(contentsOf: $0) }
        return d
    }
}

/// Renders text with AVSpeechSynthesizer.write() (never `say -o`, which truncates Eloquence voices).
/// `stopSpeaking` is a no-op in write mode (research I11), so cuts happen in our pacer, not here.
@MainActor
public final class SpeechSynth {
    private let synth = AVSpeechSynthesizer()
    public let outputRate: Int
    /// Make speech loud and clear on the doorbell's small speaker (`doorLoudness`); off for simulated voices.
    public let doorLoud: Bool
    /// Shared instance for callers that only need occasional renders (the simulator's visitors).
    public static let shared = SpeechSynth()

    public init(outputRate: Int = 16000, doorLoud: Bool = false) {
        self.outputRate = outputRate
        self.doorLoud = doorLoud
    }

    public func render(_ text: String, voice: String, rate: Float = 0.5, pitch: Float = 1.0) async throws -> RenderedSentence {
        guard let v = AVSpeechSynthesisVoice(identifier: voice) ?? (voice == Voices.butler ? AVSpeechSynthesisVoice(identifier: Voices.butlerFallback) : nil) else {
            throw SynthError.voiceMissing(voice)
        }
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = v
        utterance.rate = rate
        utterance.pitchMultiplier = pitch
        let collected = try await collect(utterance)
        guard !collected.frames.isEmpty else { throw SynthError.renderFailed }
        var pcm = Self.resample(collected.frames, from: collected.rate, to: outputRate)
        if doorLoud { pcm = Self.doorLoudness(pcm, rate: outputRate) }
        let ratio = Double(outputRate) / collected.rate
        let markers = collected.markers.map { (loc: $0.loc, sample: Int(Double($0.frame) * ratio)) }
        return RenderedSentence(text: text, sampleRate: outputRate, pcm: pcm,
                                charOffsets: Self.charOffsets(textCount: text.utf16.count, markers: markers, total: pcm.count))
    }

    private struct Collected { var frames: [Float] = []; var rate: Double = 22050; var markers: [(loc: Int, frame: Int)] = [] }

    private func collect(_ utterance: AVSpeechUtterance) async throws -> Collected {
        final class Box: @unchecked Sendable {
            var c = Collected()
            var resumed = false
        }
        let box = Box()
        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Collected, Error>) in
            synth.write(utterance, toBufferCallback: { buffer in
                guard let pcm = buffer as? AVAudioPCMBuffer else { return }
                if pcm.frameLength == 0 {
                    if !box.resumed { box.resumed = true; cont.resume(returning: box.c) }
                    return
                }
                box.c.rate = pcm.format.sampleRate
                if let ch = pcm.floatChannelData {
                    box.c.frames.append(contentsOf: UnsafeBufferPointer(start: ch[0], count: Int(pcm.frameLength)))
                } else if let ch = pcm.int16ChannelData {
                    box.c.frames.append(contentsOf: UnsafeBufferPointer(start: ch[0], count: Int(pcm.frameLength)).map { Float($0) / 32768 })
                }
            }, toMarkerCallback: { markers in
                for m in markers where m.mark == .word {
                    // byteSampleOffset is in bytes of the Float32 output (measured: 4 bytes per frame).
                    box.c.markers.append((loc: m.textRange.location, frame: Int(m.byteSampleOffset) / 4))
                }
            })
        }
    }

    /// Linear resampling to Int16 at the talk rate; good enough for speech at 16 kHz.
    static func resample(_ input: [Float], from: Double, to: Int) -> [Int16] {
        let ratio = from / Double(to)
        let outCount = Int(Double(input.count) / ratio)
        var out = [Int16](repeating: 0, count: outCount)
        for i in 0..<outCount {
            let pos = Double(i) * ratio
            let i0 = Int(pos), frac = Float(pos - Double(i0))
            let a = input[min(i0, input.count - 1)], b = input[min(i0 + 1, input.count - 1)]
            let v = (a + (b - a) * frac) * 0.92
            out[i] = Int16(max(-32767, min(32767, v * 32767)))
        }
        return out
    }

    /// The D340W's speaker is small and already at 100 % (owner report: "the automatic voice is quiet").
    /// Drop the lows it cannot reproduce (they only eat headroom), raise speech to about −8 dBFS RMS
    /// (at most ×5) and round off peaks with a soft limiter instead of clipping.
    nonisolated public static func doorLoudness(_ pcm: [Int16], rate: Int, targetRMS: Float = 0.4, maxGain: Float = 5) -> [Int16] {
        guard !pcm.isEmpty else { return pcm }
        let rc: Float = 1 / (2 * .pi * 180), dt: Float = 1 / Float(rate), a = rc / (rc + dt)
        var x = pcm.map { Float($0) / 32768 }
        var prevIn: Float = 0, prevOut: Float = 0
        for i in x.indices {
            let v = x[i]
            prevOut = a * (prevOut + v - prevIn)
            prevIn = v
            x[i] = prevOut
        }
        let voiced = x.filter { abs($0) > 0.01 }
        guard !voiced.isEmpty else { return pcm }
        let rms = (voiced.reduce(0) { $0 + $1 * $1 } / Float(voiced.count)).squareRoot()
        let gain = min(maxGain, max(1, targetRMS / max(rms, 1e-4)))
        let knee: Float = 0.75, room: Float = 0.99 - knee
        return x.map { v in
            let y = v * gain, m = abs(y)
            let limited = m <= knee ? m : knee + room * tanh((m - knee) / room)
            return Int16((y < 0 ? -limited : limited) * 32767)
        }
    }

    /// Spread the coarse word markers over character boundaries (markers arrive in bursts, research §12.3).
    static func charOffsets(textCount: Int, markers: [(loc: Int, sample: Int)], total: Int) -> [Int] {
        var anchors: [(loc: Int, sample: Int)] = [(0, 0)]
        var lastSample = 0
        for m in markers.sorted(by: { $0.loc < $1.loc }) where m.loc > anchors.last!.loc && m.sample > lastSample {
            anchors.append((m.loc, min(m.sample, total)))
            lastSample = m.sample
        }
        anchors.append((textCount, total))
        var out = [Int](repeating: 0, count: textCount + 1)
        for i in 0...textCount {
            var k = 0
            while k + 1 < anchors.count && anchors[k + 1].loc <= i { k += 1 }
            if k + 1 >= anchors.count { out[i] = total; continue }
            let a = anchors[k], b = anchors[k + 1]
            let span = max(1, b.loc - a.loc)
            out[i] = a.sample + (b.sample - a.sample) * (i - a.loc) / span
        }
        return out
    }
}

/// Pre-rendered butler sentences, keyed by voice and text (design §7.3: templates render at startup).
@MainActor
public final class PhraseCache {
    private var cache: [String: RenderedSentence] = [:]
    private let synth: SpeechSynth
    public let voice: String
    /// AVSpeechUtterance rate (0.5 is the standard pace).
    public let rate: Float

    public init(synth: SpeechSynth, voice: String = Voices.butler, rate: Float = 0.5) {
        self.synth = synth
        self.voice = voice
        self.rate = rate
    }

    public func sentence(_ text: String) async throws -> RenderedSentence {
        if let hit = cache[text] { return hit }
        let r = try await synth.render(text, voice: voice, rate: rate)
        cache[text] = r
        return r
    }

    public func prewarm(_ texts: [String]) async {
        for t in texts where cache[t] == nil {
            if let r = try? await synth.render(t, voice: voice, rate: rate) { cache[t] = r }
        }
    }

    public var count: Int { cache.count }
}

/// A short soft two-tone cue (880 → 660 Hz) played to the visitor at the takeover cut (design §5.5).
public enum Cue {
    public static func twoTone(sampleRate: Int = 16000) -> RenderedSentence {
        let n = sampleRate * 3 / 10
        var pcm = [Int16](repeating: 0, count: n)
        for i in 0..<n {
            let t = Double(i) / Double(sampleRate)
            let f = i < n / 2 ? 880.0 : 660.0
            let env = min(1, min(Double(i), Double(n - i)) / Double(sampleRate / 100)) * 0.18
            pcm[i] = Int16(sin(2 * .pi * f * t) * env * 32767)
        }
        return RenderedSentence(text: "♪", sampleRate: sampleRate, pcm: pcm, charOffsets: [0, n])
    }
}
