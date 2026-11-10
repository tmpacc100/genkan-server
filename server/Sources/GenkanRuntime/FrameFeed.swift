import CoreGraphics
import Foundation

/// Decoded door frames for face sampling (design §0.8.1's MediaPipeline, video half): one ffmpeg reads
/// go2rtc's loopback restream and writes raw BGRA at a few frames per second, only while a visit runs.
///
/// go2rtc's `/api/frame.jpeg` (the old path) transcodes one keyframe per request, so six requests gave a
/// handful of near-identical frames seconds apart. A decoded stream gives every frame, and the caller keeps
/// the best faces. Frames stay on this Mac.
final class FrameFeed: @unchecked Sendable {
    static let width = 896
    static let height = 672
    private let ffmpeg: String
    private let rtsp: String

    init(ffmpeg: String, rtsp: String) {
        self.ffmpeg = ffmpeg
        self.rtsp = rtsp
    }

    var available: Bool { FileManager.default.isExecutableFile(atPath: ffmpeg) }

    /// ffmpeg's command line (a pattern for the orphan sweep matches it).
    func arguments(fps: Int, seconds: Double) -> [String] {
        ["-hide_banner", "-loglevel", "error", "-rtsp_transport", "tcp", "-fflags", "nobuffer", "-flags", "low_delay",
         "-i", rtsp, "-t", String(format: "%.1f", seconds), "-an",
         "-vf", "fps=\(fps),scale=\(Self.width):\(Self.height)", "-f", "rawvideo", "-pix_fmt", "bgra", "pipe:1"]
    }

    /// Matches only this stack's feed (its go2rtc port), so another stack's ffmpeg is never swept.
    var sweepPattern: String { "\(rtsp.split(separator: "@").last.map(String.init) ?? rtsp) -t .* -an -vf fps=" }

    /// Frames for up to `seconds`. Old frames are dropped while the consumer is busy (it always gets one of
    /// the newest two). Cancelling the consumer, or the stream ending, stops ffmpeg.
    func frames(fps: Int, seconds: Double) -> AsyncStream<CGImage>? {
        guard available else { return nil }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: ffmpeg)
        p.arguments = arguments(fps: fps, seconds: seconds)
        let out = Pipe()
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        let frameBytes = Self.width * Self.height * 4
        let (stream, continuation) = AsyncStream<CGImage>.makeStream(bufferingPolicy: .bufferingNewest(2))
        let buffer = FrameBuffer(frameBytes: frameBytes)
        out.fileHandleForReading.readabilityHandler = { h in
            let data = h.availableData
            if data.isEmpty {
                h.readabilityHandler = nil
                continuation.finish()
                return
            }
            for frame in buffer.append(data) {
                if let img = Self.image(frame) { continuation.yield(img) }
            }
        }
        p.terminationHandler = { _ in continuation.finish() }
        continuation.onTermination = { _ in
            if p.isRunning { p.terminate() }
        }
        do {
            try p.run()
        } catch {
            continuation.finish()
            return nil
        }
        return stream
    }

    /// One BGRA frame as a CGImage (the bytes are copied into the image's provider).
    static func image(_ bgra: Data) -> CGImage? {
        guard bgra.count == width * height * 4, let provider = CGDataProvider(data: bgra as CFData) else { return nil }
        let info = CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue)
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                       space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: info, provider: provider, decode: nil,
                       shouldInterpolate: false, intent: .defaultIntent)
    }
}

/// Cuts a byte stream into fixed-size frames.
final class FrameBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var pending = Data()
    let frameBytes: Int

    init(frameBytes: Int) { self.frameBytes = frameBytes }

    func append(_ data: Data) -> [Data] {
        lock.withLock {
            pending.append(data)
            var frames: [Data] = []
            while pending.count >= frameBytes {
                frames.append(Data(pending.prefix(frameBytes)))
                pending.removeFirst(frameBytes)
            }
            return frames
        }
    }
}
