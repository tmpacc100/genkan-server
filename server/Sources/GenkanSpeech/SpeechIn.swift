import AVFoundation
import CoreMedia
import Foundation
import Speech

/// What the door microphone heard, after echo gating (design §7.6) and endpointing.
public enum HeardEvent: Sendable, Equatable {
    case voiceStart
    case voiceEnd
    case volatile(String)
    case final(String, confidence: Double)
}

/// The speech recognizer seam: DictationTranscriber in production, the simulator's oracle in CI.
public protocol SpeechRecognizerEngine: AnyObject, Sendable {
    var heard: AsyncStream<HeardEvent> { get }
    func start() async throws
    /// One 20 ms chunk of 16 kHz door audio; `gated` = the door speaker is audible (echo window).
    func feed(_ chunk: [Int16], gated: Bool)
}

/// Energy VAD with an adaptive noise floor and a 600 ms hangover (research I9).
public struct VAD: Sendable {
    public var noiseFloor: Float = 0.004
    public var hangoverMs = 600
    public var minVoiceMs = 300
    public private(set) var inSpeech = false
    public private(set) var voicedMs = 0
    public private(set) var silentMs = 0

    public init() {}

    public enum Edge: Sendable, Equatable { case none, start, end }

    /// Feed one 20 ms chunk; returns a start once voice lasted `minVoiceMs`, an end after the hangover.
    public mutating func feed(_ chunk: [Int16]) -> Edge {
        var sum: Float = 0
        for s in chunk { let f = Float(s) / 32768; sum += f * f }
        let rms = (sum / Float(max(1, chunk.count))).squareRoot()
        let threshold = max(0.012, noiseFloor * 3.5)
        let voiced = rms > threshold
        if !voiced && !inSpeech { noiseFloor = noiseFloor * 0.98 + rms * 0.02 }
        if voiced {
            voicedMs += 20
            silentMs = 0
            if !inSpeech && voicedMs >= minVoiceMs {
                inSpeech = true
                return .start
            }
        } else {
            silentMs += 20
            if !inSpeech { voicedMs = max(0, voicedMs - 20) }
            if inSpeech && silentMs >= hangoverMs {
                inSpeech = false
                voicedMs = 0
                return .end
            }
        }
        return .none
    }
}

/// On-device Japanese recognition with DictationTranscriber (measured best for ja-JP turn-taking,
/// research §12.2): our own VAD, then `finalize(through:)` with a timeout that falls back to the last
/// volatile text (§0.8.9). Echo-gated audio is replaced by silence so the butler is never transcribed.
public final class DictationEngine: SpeechRecognizerEngine, @unchecked Sendable {
    public let heard: AsyncStream<HeardEvent>
    private let continuation: AsyncStream<HeardEvent>.Continuation
    private let lock = NSLock()
    private var vad = VAD()
    private var inputContinuation: AsyncStream<AnalyzerInput>.Continuation?
    private var analyzer: SpeechAnalyzer?
    private var format: AVAudioFormat?
    private var fedSeconds: Double = 0
    private var lastVoiceAt: Double = 0
    private var fragments: [String] = []
    private var lastVolatile = ""
    private var finalizing = false
    private let locale: Locale

    public init(locale: Locale = Locale(identifier: "ja_JP")) {
        self.locale = locale
        (heard, continuation) = AsyncStream.makeStream(of: HeardEvent.self, bufferingPolicy: .unbounded)
    }

    public func start() async throws {
        let module = DictationTranscriber(locale: locale, contentHints: [.shortForm, .farField], transcriptionOptions: [.punctuation],
                                          reportingOptions: [.volatileResults, .frequentFinalization], attributeOptions: [.audioTimeRange])
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [module]) {
            try await request.downloadAndInstall()
        }
        guard let fmt = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module]) else {
            throw SynthError.renderFailed
        }
        let analyzer = SpeechAnalyzer(modules: [module], options: .init(priority: .userInitiated, modelRetention: .processLifetime))
        try await analyzer.prepareToAnalyze(in: fmt)
        let (stream, cont) = AsyncStream.makeStream(of: AnalyzerInput.self)
        try await analyzer.start(inputSequence: stream)
        lock.withLock {
            self.analyzer = analyzer
            self.format = fmt
            self.inputContinuation = cont
        }
        Task.detached { [weak self] in
            do {
                for try await r in module.results {
                    let text = String(r.text.characters)
                    self?.result(text, final: r.isFinal)
                }
            } catch {
                FileHandle.standardError.write(Data("genkand: dictation results ended: \(error)\n".utf8))
            }
        }
    }

    private func result(_ text: String, final: Bool) {
        lock.withLock {
            if final {
                if !text.isEmpty { fragments.append(text) }
                lastVolatile = ""
            } else {
                lastVolatile = text
            }
        }
        if !final, !text.isEmpty { continuation.yield(.volatile(text)) }
    }

    public func feed(_ chunk: [Int16], gated: Bool) {
        let samples = gated ? [Int16](repeating: 0, count: chunk.count) : chunk
        let (cont, fmt) = lock.withLock { (inputContinuation, format) }
        guard let cont, let fmt, let buffer = Self.buffer(samples, format: fmt) else { return }
        cont.yield(AnalyzerInput(buffer: buffer))
        let edge: VAD.Edge = lock.withLock {
            fedSeconds += Double(chunk.count) / 16000
            let e = vad.feed(samples)
            if vad.inSpeech || e == .start { lastVoiceAt = fedSeconds }
            return e
        }
        switch edge {
        case .start:
            lock.withLock { fragments.removeAll() }
            continuation.yield(.voiceStart)
        case .end:
            continuation.yield(.voiceEnd)
            finalizeUtterance()
        case .none:
            break
        }
    }

    private func finalizeUtterance() {
        let (analyzer, through) = lock.withLock { (self.analyzer, lastVoiceAt + 0.1) }
        guard let analyzer else { return }
        Task.detached { [weak self] in
            guard let self else { return }
            // finalize(through:) waits until audio past `through` was fed; the reader feeds continuously.
            let done = await withTaskGroup(of: Bool.self) { group in
                group.addTask {
                    try? await analyzer.finalize(through: CMTime(seconds: through, preferredTimescale: 16000))
                    return true
                }
                group.addTask {
                    try? await Task.sleep(for: .milliseconds(1200))
                    return false
                }
                let first = await group.next() ?? false
                group.cancelAll()
                return first
            }
            try? await Task.sleep(for: .milliseconds(30))
            let text: String = self.lock.withLock {
                var parts = self.fragments
                if parts.isEmpty || !done, !self.lastVolatile.isEmpty { parts.append(self.lastVolatile) }
                self.fragments.removeAll()
                self.lastVolatile = ""
                return parts.joined()
            }
            let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !clean.isEmpty { self.continuation.yield(.final(clean, confidence: done ? 0.95 : 0.7)) }
        }
    }

    static func buffer(_ samples: [Int16], format: AVAudioFormat) -> AVAudioPCMBuffer? {
        guard let src = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: true),
              let buf = AVAudioPCMBuffer(pcmFormat: src, frameCapacity: AVAudioFrameCount(samples.count)) else { return nil }
        buf.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { p in
            if let dst = buf.int16ChannelData { dst[0].update(from: p.baseAddress!, count: samples.count) }
        }
        if format.commonFormat == .pcmFormatInt16 && format.sampleRate == 16000 { return buf }
        // Convert if the analyzer prefers another format.
        guard let conv = AVAudioConverter(from: src, to: format),
              let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(Double(samples.count) * format.sampleRate / 16000) + 16) else { return nil }
        var used = false
        var error: NSError?
        conv.convert(to: out, error: &error) { _, status in
            if used { status.pointee = .noDataNow; return nil }
            used = true
            status.pointee = .haveData
            return buf
        }
        return error == nil ? out : nil
    }

    /// Transcribe a finished clip (the owner's push-to-talk), file-mode speed.
    public static func transcribe(_ samples: [Int16], locale: Locale = Locale(identifier: "ja_JP")) async -> String {
        let module = DictationTranscriber(locale: locale, contentHints: [.shortForm], transcriptionOptions: [.punctuation],
                                          reportingOptions: [.frequentFinalization], attributeOptions: [])
        do {
            // Reserving the locale is what makes the on-device model usable (research I10).
            if let request = try await AssetInventory.assetInstallationRequest(supporting: [module]) {
                try await request.downloadAndInstall()
            }
            guard let fmt = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module]) else { return "" }
            let padded = samples + [Int16](repeating: 0, count: 12800)
            var buffers: [AVAudioPCMBuffer] = []
            for i in stride(from: 0, to: padded.count, by: 1600) {
                if let b = buffer(Array(padded[i..<min(i + 1600, padded.count)]), format: fmt) { buffers.append(b) }
            }
            let collector = Task { () -> String in
                var text = ""
                for try await r in module.results where r.isFinal { text += String(r.text.characters) }
                return text
            }
            let analyzer = SpeechAnalyzer(modules: [module])
            try await analyzer.prepareToAnalyze(in: fmt)
            let (stream, cont) = AsyncStream.makeStream(of: AnalyzerInput.self)
            try await analyzer.start(inputSequence: stream)
            for b in buffers { cont.yield(AnalyzerInput(buffer: b)) }
            cont.finish()
            try await analyzer.finalizeAndFinishThroughEndOfInput()
            return (try? await collector.value) ?? ""
        } catch {
            FileHandle.standardError.write(Data("genkan: owner clip transcription failed: \(error)\n".utf8))
            return ""
        }
    }
}

/// CI engine: the simulator reports what the visitor said, with realistic timing (design §0.8.9).
public final class OracleEngine: SpeechRecognizerEngine, @unchecked Sendable {
    public let heard: AsyncStream<HeardEvent>
    private let continuation: AsyncStream<HeardEvent>.Continuation

    public init() {
        (heard, continuation) = AsyncStream.makeStream(of: HeardEvent.self, bufferingPolicy: .unbounded)
    }

    public func start() async throws {}
    public func feed(_ chunk: [Int16], gated: Bool) {}

    public func oracle(kind: String, text: String?, confidence: Double) {
        switch kind {
        case "start": continuation.yield(.voiceStart)
        case "final":
            continuation.yield(.voiceEnd)
            if let text, !text.isEmpty { continuation.yield(.final(text, confidence: confidence)) }
        default: break
        }
    }
}
