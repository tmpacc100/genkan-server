import Foundation
import Testing
@testable import GenkanDevice

@Suite struct BCPTests {
    @Test func framesRoundTripAcrossArbitraryChunking() {
        var m = BCPMessage(type: "edge"); m.kind = "press"; m.on = true; m.providerSeq = 4
        let block = PCMBlock(seq: 9, samples: (0..<1025).map { Int16(truncatingIfNeeded: $0 * 31 - 9000) })
        let bytes = BCPFrame.encode(m) + BCPFrame.encode(block) + BCPFrame.encode(BCPMessage(type: "ping"))
        var d = BCPFrame.Decoder()
        var out: [BCPFrame.Decoded] = []
        var i = 0
        while i < bytes.count {               // feed in 7-byte chunks
            out += d.feed(bytes.subdata(in: i..<min(bytes.count, i + 7)))
            i += 7
        }
        #expect(out == [.message(m), .block(block), .message(BCPMessage(type: "ping"))])
    }

    @Test func unixSocketRoundTrip() async throws {
        let path = NSTemporaryDirectory() + "bcp-\(UUID().uuidString.prefix(8)).sock"
        let listener = try BCPListener(path: path)
        listener.start()
        try await Task.sleep(for: .milliseconds(100))
        let client = BCPConnection(path: path)
        client.start()
        var hello = BCPMessage(type: "hello"); hello.proto = 1
        client.send(hello)
        var serverSide: BCPConnection?
        for await c in listener.connections { serverSide = c; break }
        let server = try #require(serverSide)
        var got: BCPFrame.Decoded?
        for await f in server.frames { got = f; break }
        #expect(got == .message(hello))
        server.send(PCMBlock(seq: 1, samples: [1, -2, 3]))
        var back: BCPFrame.Decoded?
        for await f in client.frames { back = f; break }
        #expect(back == .block(PCMBlock(seq: 1, samples: [1, -2, 3])))
        client.cancel(); server.cancel(); listener.cancel()
    }
}
