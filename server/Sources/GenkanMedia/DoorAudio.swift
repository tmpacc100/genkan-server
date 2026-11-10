import Foundation

/// Reads the door microphone from go2rtc's loopback RTSP restream through a supervised ffmpeg child and
/// yields 20 ms chunks of 16 kHz mono Int16 (design §0.8.1). Restarts with backoff; the child is killed
/// with its parent (process group) and swept at startup (research C9).
public final class DoorAudioReader: @unchecked Sendable {
    public static let rate = 16000
    public static let chunk = 320

    private let url: String
    private let ffmpeg: String
    private let lock = NSLock()
    private var process: Process?
    private var running = false
    private var continuation: AsyncStream<[Int16]>.Continuation?
    public let chunks: AsyncStream<[Int16]>
    private var leftover = Data()
    public private(set) var restarts = 0

    public init(rtspURL: String, ffmpeg: String = "/opt/homebrew/bin/ffmpeg") {
        url = rtspURL
        self.ffmpeg = ffmpeg
        var c: AsyncStream<[Int16]>.Continuation?
        chunks = AsyncStream(bufferingPolicy: .bufferingNewest(500)) { c = $0 }
        continuation = c
    }

    public func start() {
        lock.withLock { running = true }
        launch()
    }

    public func stop() {
        lock.withLock { running = false }
        process?.terminate()
        continuation?.finish()
    }

    private func launch() {
        guard lock.withLock({ running }) else { return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: ffmpeg)
        p.arguments = ["-hide_banner", "-loglevel", "error", "-nostdin",
                       "-rtsp_transport", "tcp", "-fflags", "nobuffer", "-flags", "low_delay", "-probesize", "32768", "-analyzeduration", "0",
                       "-i", url, "-vn", "-ac", "1", "-ar", "\(Self.rate)", "-f", "s16le", "pipe:1"]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        out.fileHandleForReading.readabilityHandler = { [weak self] h in
            let data = h.availableData
            guard !data.isEmpty else { return }
            self?.consume(data)
        }
        p.terminationHandler = { [weak self] _ in
            guard let self else { return }
            out.fileHandleForReading.readabilityHandler = nil
            self.lock.withLock { self.restarts += 1 }
            DispatchQueue.global().asyncAfter(deadline: .now() + 1) { self.launch() }
        }
        do {
            try p.run()
            lock.withLock { process = p }
        } catch {
            DispatchQueue.global().asyncAfter(deadline: .now() + 2) { [weak self] in self?.launch() }
        }
    }

    private func consume(_ data: Data) {
        var buf = lock.withLock { () -> Data in
            leftover.append(data)
            let d = leftover
            return d
        }
        let bytesPerChunk = Self.chunk * 2
        var chunks: [[Int16]] = []
        while buf.count >= bytesPerChunk {
            let piece = buf.prefix(bytesPerChunk)
            chunks.append(piece.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) })
            buf.removeFirst(bytesPerChunk)
        }
        lock.withLock { leftover = Data(buf) }
        for c in chunks { continuation?.yield(c) }
    }
}

/// Kill ffmpeg children left behind by a previous genkand (macOS has no PDEATHSIG, research C9).
public enum OrphanSweeper {
    public static func sweep(matching marker: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
        p.arguments = ["-f", marker]
        try? p.run()
        p.waitUntilExit()
    }
}
