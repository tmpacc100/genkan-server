import Foundation
import Hummingbird
import SimKit

// d340sim: the simulated Reolink D340 (design §4.3). Usage:
//   d340sim --bcp var/run/bcp.sock --rtsp rtsp://user:pass@127.0.0.1:18554/door_ext --control 18081 [--oracle]
let args = CommandLine.arguments
func value(_ flag: String, _ fallback: String) -> String {
    if let i = args.firstIndex(of: flag), i + 1 < args.count { return args[i + 1] }
    return fallback
}
let root = URL(fileURLWithPath: value("--root", FileManager.default.currentDirectoryPath))
let work = URL(fileURLWithPath: value("--work", NSTemporaryDirectory()))
let config = SimDoorbell.Config(
    bcpSocket: value("--bcp", root.appending(path: "var/run/bcp.sock").path),
    rtspURL: value("--rtsp", "rtsp://127.0.0.1:18554/door_ext"),
    stillsDir: root.appending(path: "sim/stills"),
    scenariosDir: root.appending(path: "sim/scenarios"),
    workDir: work,
    ffmpeg: value("--ffmpeg", "/opt/homebrew/bin/ffmpeg"),
    oracleSpeech: args.contains("--oracle"))
let sim = SimDoorbell(config: config)
do {
    try sim.start()
} catch {
    FileHandle.standardError.write(Data("d340sim: failed to start: \(error)\n".utf8))
    exit(1)
}
signal(SIGTERM, SIG_IGN)
let term = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
term.setEventHandler { sim.stop(); exit(0) }
term.resume()
let app = SimControl.makeApp(sim: sim, host: "127.0.0.1", port: Int(value("--control", "18081")) ?? 18081)
try await app.runService()
