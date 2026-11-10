import Foundation

/// Records each visit from go2rtc's door stream into `media/<visit>/clip.mp4` with ffmpeg (video copied, audio
/// to AAC). Recording stops a few seconds after the visit ends so the visitor walking away is on it; the file
/// only appears once ffmpeg has finished writing it. Everything stays on this Mac.
final class ClipRecorder: @unchecked Sendable {
    static let maxSeconds = 300
    /// The `-t` marker and this stack's media directory let a restart sweep a recorder left by a crash without
    /// touching another stack's.
    var sweepPattern: String { "door_ext -t \(Self.maxSeconds) .*\(mediaDir.path)" }

    private let ffmpeg: String
    private let rtsp: String
    private let mediaDir: URL
    private let lock = NSLock()
    private var running: [String: Process] = [:]

    init(ffmpeg: String, rtsp: String, mediaDir: URL) {
        self.ffmpeg = ffmpeg
        self.rtsp = rtsp
        self.mediaDir = mediaDir
    }

    static func clipURL(mediaDir: URL, visitId: String) -> URL { mediaDir.appending(path: "\(visitId)/clip.mp4") }

    func start(visitId: String) {
        guard FileManager.default.isExecutableFile(atPath: ffmpeg) else { return }
        let dir = mediaDir.appending(path: visitId)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let part = dir.appending(path: "clip.part.mp4")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: ffmpeg)
        p.arguments = ["-hide_banner", "-loglevel", "error", "-rtsp_transport", "tcp", "-i", rtsp, "-t", "\(Self.maxSeconds)",
                       "-map", "0:v:0", "-map", "0:a:0?", "-c:v", "copy", "-c:a", "aac", "-b:a", "64k",
                       "-movflags", "+faststart", "-f", "mp4", "-y", part.path]
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        let final = dir.appending(path: "clip.mp4")
        p.terminationHandler = { [weak self] _ in
            // A clip shorter than a second is noise (the stream was not ready); keep nothing then.
            if let size = (try? FileManager.default.attributesOfItem(atPath: part.path))?[.size] as? Int, size > 20_000 {
                try? FileManager.default.removeItem(at: final)
                try? FileManager.default.moveItem(at: part, to: final)
            } else {
                try? FileManager.default.removeItem(at: part)
            }
            self?.lock.withLock { _ = self?.running.removeValue(forKey: visitId) }
        }
        do {
            try p.run()
            lock.withLock { running[visitId] = p }
        } catch {
            FileHandle.standardError.write(Data("genkand: clip recorder failed to start: \(error)\n".utf8))
        }
    }

    /// Stop after `delay` seconds; ffmpeg finishes the file on SIGINT.
    func stop(visitId: String, after delay: Double = 4) {
        Task.detached { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let p = self?.lock.withLock({ self?.running[visitId] }), p.isRunning else { return }
            p.interrupt()
            try? await Task.sleep(for: .seconds(6))
            if p.isRunning { p.terminate() }
        }
    }
}
