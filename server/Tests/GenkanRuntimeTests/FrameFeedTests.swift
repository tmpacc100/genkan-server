import Foundation
import Testing
@testable import GenkanRuntime

/// The decoded door stream is cut into whole BGRA frames that become images (faces are sampled from them).
@Suite struct FrameFeedTests {
    @Test func bytesAreCutIntoWholeFramesAcrossReads() {
        let b = FrameBuffer(frameBytes: 10)
        #expect(b.append(Data(count: 7)).isEmpty)
        #expect(b.append(Data(count: 7)).count == 1)       // 14 bytes: one frame, 4 left over
        #expect(b.append(Data(count: 26)).count == 3)      // 30 bytes: three frames
    }

    @Test func aFrameBecomesAnImageOfTheStreamSize() {
        let bytes = Data(repeating: 0x80, count: FrameFeed.width * FrameFeed.height * 4)
        let img = FrameFeed.image(bytes)
        #expect(img?.width == FrameFeed.width && img?.height == FrameFeed.height)
        #expect(FrameFeed.image(Data(count: 16)) == nil)
    }

    @Test func sweepMatchesOnlyThisStacksPort() {
        let feed = FrameFeed(ffmpeg: "/usr/bin/false", rtsp: "rtsp://genkan:pw@127.0.0.1:28754/door_ext")
        #expect(feed.sweepPattern.hasPrefix("127.0.0.1:28754/door_ext -t "))
        #expect(!feed.sweepPattern.contains("pw"))
    }
}
