import Foundation
import Testing
@testable import GenkanSpeech

@Suite struct EchoGateTests {
    static let relay = "家の者から、『玄関前に置いてください』とのことです。"

    /// Recorded 2026-11-09 on the phone rig: the tail of the relay came back as 「ダサイとのことです。。」. The
    /// segment began 1.1 s after the sentence ended, but the final only landed 5.7 s after it.
    @Test func misheardTailIsEchoWhenItsSegmentStartedRightAfterTheButler() {
        let g = EchoGate()
        g.played(start: 100, end: 104, pcm: [], text: Self.relay)
        #expect(g.isEcho("ダサイとのことです。。", now: 109.7, heardFrom: 105.1))
        // Without the segment start the old arrival-time window let it through.
        #expect(!g.isEcho("ダサイとのことです。。", now: 109.7))
    }

    @Test func realReplyIsNotEcho() {
        let g = EchoGate()
        g.played(start: 100, end: 104, pcm: [], text: Self.relay)
        #expect(!g.isEcho("はい、置いておきます。", now: 107, heardFrom: 104.5))
        g.played(start: 110, end: 113, pcm: [], text: "お手数ですが、不在票を入れていただけますか。")
        #expect(!g.isEcho("わかりました。不在票を入れておきます。", now: 116, heardFrom: 113.5))
    }

    @Test func butlerWordsRepeatedLaterAreARealReply() {
        let g = EchoGate()
        g.played(start: 100, end: 104, pcm: [], text: Self.relay)
        #expect(!g.isEcho("玄関前に置いてください", now: 112, heardFrom: 109))
    }

    @Test func bracketsDoNotBreakTheMatch() {
        #expect(EchoGate.bigrams("『玄関前』") == EchoGate.bigrams("玄関前"))
    }
}

@Suite struct DoorLoudnessTests {
    @Test func quietSpeechGetsLouderWithoutClipping() {
        // A 400 Hz tone at about −20 dBFS stands in for quiet speech.
        let pcm = (0..<16000).map { Int16(3277 * sin(2 * Double.pi * 400 * Double($0) / 16000)) }
        let out = SpeechSynth.doorLoudness(pcm, rate: 16000)
        func rms(_ a: [Int16]) -> Double { (a.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(a.count)).squareRoot() }
        #expect(rms(out) > rms(pcm) * 2.5)
        #expect(out.allSatisfy { abs(Int($0)) < 32767 })
    }

    @Test func silenceStaysSilent() {
        #expect(SpeechSynth.doorLoudness([Int16](repeating: 0, count: 800), rate: 16000).allSatisfy { $0 == 0 })
    }
}

/// Door-mic chunks arrive in bursts; their timestamps must still be 20 ms apart (echo calibration).
@Suite struct SampleClockTests {
    @Test func burstsAreSpreadByDurationAndStallsReanchor() {
        var c = SampleClock()
        let first = c.stamp(samples: 320, arrival: 10.0)
        #expect(abs(first - 9.98) < 1e-9)
        // Five more chunks delivered at the same instant: 20 ms apart, not stacked.
        let burst = (0..<5).map { _ in c.stamp(samples: 320, arrival: 10.1) }
        for (i, t) in burst.enumerated() { #expect(abs(t - (10.0 + Double(i) * 0.02)) < 1e-9) }
        // A two-second stall: back to arrival time.
        let after = c.stamp(samples: 320, arrival: 12.5)
        #expect(abs(after - 12.48) < 1e-9)
    }
}
