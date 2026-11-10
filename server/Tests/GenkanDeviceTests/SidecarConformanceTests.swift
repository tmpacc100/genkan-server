import Foundation
import Testing
@testable import GenkanDevice

/// genkand's real BCP client against the Python `bcp-sidecar` (with its fake doorbell): the same seam the
/// D340 will use. Skipped when uv is not installed.
@Suite(.serialized) struct SidecarConformanceTests {
    static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
    static let uv = ["/opt/homebrew/bin/uv", "/usr/local/bin/uv"].first { FileManager.default.isExecutableFile(atPath: $0) }

    @Test(.enabled(if: uv != nil)) func helloEdgesAndTalkAgainstTheSidecar() async throws {
        let sock = NSTemporaryDirectory() + "sidecar-\(UUID().uuidString.prefix(6)).sock"
        let p = Process()
        p.executableURL = URL(fileURLWithPath: Self.uv!)
        p.arguments = ["run", "--project", Self.root.appending(path: "sidecar").path, "bcp-sidecar", "--fake", "--socket", sock]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        defer { p.terminate() }
        for _ in 0..<100 where !FileManager.default.fileExists(atPath: sock) { try await Task.sleep(for: .milliseconds(100)) }

        let device = BCPDevice(socketPath: sock, oracle: false)
        device.start()
        defer { device.stop() }
        var hello: (String, Bool, TalkFormat?)?
        var opened: Int?
        var acks: [UInt32] = []
        var ready: Int?
        for await e in device.events {
            switch e {
            case .hello(let provider, let sim, _, let talk):
                hello = (provider, sim, talk)
                device.openTalk()
            case .talkOpened(let s, _):
                opened = s
                for seq in 1...3 { device.send(PCMBlock(seq: UInt32(seq), samples: [Int16](repeating: 100, count: 1025))) }
            case .talkAck(let seq, _):
                acks.append(seq)
                if acks.count == 3 { device.resetTalk(session: opened ?? 0, reopen: true) }
            case .talkReady(let s):
                ready = s
            default:
                break
            }
            if ready != nil { break }
        }
        #expect(hello?.0 == "bcp-sidecar")
        #expect(hello?.1 == false)
        #expect(hello?.2 == TalkFormat(sampleRate: 16000, samplesPerBlock: 1025))
        #expect(acks == [1, 2, 3])
        #expect(ready == (opened ?? 0) + 1)
    }
}
