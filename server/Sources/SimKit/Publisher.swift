import Foundation

/// Publishes the simulated camera as an RTSP stream into go2rtc through an ffmpeg child: raw BGRA video on
/// stdin and s16le audio through a FIFO (design §0.8.1). Restarts ffmpeg if it exits.
final class Publisher: @unchecked Sendable {
    let url: String
    let width: Int
    let height: Int
    let audio = FileHandleWriter(label: "d340sim.audio", maxInFlight: 50)
    let video = FileHandleWriter(label: "d340sim.video", maxInFlight: 3)
    private var process: Process?
    private let fifo: String
    private var stopped = false
    private let ffmpeg: String

    init(url: String, width: Int, height: Int, workDir: URL, ffmpeg: String) {
        self.url = url
        self.width = width
        self.height = height
        self.ffmpeg = ffmpeg
        fifo = workDir.appending(path: "d340sim-audio-\(getpid()).fifo").path
    }

    func start() {
        unlink(fifo)
        mkfifo(fifo, 0o600)
        launch()
    }

    private func launch() {
        guard !stopped else { return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: ffmpeg)
        p.arguments = [
            "-hide_banner", "-loglevel", "error", "-nostdin",
            "-f", "rawvideo", "-pix_fmt", "bgra", "-s", "\(width)x\(height)", "-framerate", "10", "-thread_queue_size", "64", "-i", "pipe:0",
            "-f", "s16le", "-ar", "16000", "-ac", "1", "-thread_queue_size", "512", "-i", fifo,
            "-map", "0:v", "-map", "1:a",
            "-c:v", "libx264", "-preset", "ultrafast", "-tune", "zerolatency", "-g", "10", "-bf", "0", "-pix_fmt", "yuv420p", "-b:v", "1200k",
            "-c:a", "aac", "-b:a", "48k", "-ar", "16000", "-ac", "1",
            "-f", "rtsp", "-rtsp_transport", "tcp", url,
        ]
        let stdin = Pipe()
        p.standardInput = stdin
        p.standardOutput = FileHandle.nullDevice
        p.terminationHandler = { [weak self] proc in
            guard let self, !self.stopped else { return }
            FileHandle.standardError.write(Data("d340sim: ffmpeg exited (\(proc.terminationStatus)); restarting\n".utf8))
            self.video.attach(nil)
            self.audio.attach(nil)
            DispatchQueue.global().asyncAfter(deadline: .now() + 1) { self.launch() }
        }
        do {
            try p.run()
        } catch {
            FileHandle.standardError.write(Data("d340sim: cannot start ffmpeg: \(error)\n".utf8))
            return
        }
        process = p
        video.attach(stdin.fileHandleForWriting)
        // Opening a FIFO for writing blocks until ffmpeg opens it for reading.
        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            guard let self else { return }
            let fd = open(self.fifo, O_WRONLY)
            if fd >= 0 { self.audio.attach(FileHandle(fileDescriptor: fd, closeOnDealloc: true)) }
        }
    }

    func stop() {
        stopped = true
        process?.terminate()
        unlink(fifo)
    }
}
