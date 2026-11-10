import Foundation
import Testing
@testable import GenkanCore

/// The per-visit hops that tell us where the seconds go (design §5.7).
@Suite struct LatencyLedgerTests {
    @Test func greetingReplyAndOwnerHops() {
        var l = LatencyLedger()
        l.visitStarted(at: 100)
        #expect(l.audible(at: 101.2, owner: false) == [.init(name: LatencyLedger.pressToGreeting, ms: 1200)])
        #expect(l.audible(at: 103, owner: false).isEmpty)          // a second sentence of the same turn
        l.visitorEnded(at: 110)
        #expect(l.audible(at: 112.5, owner: false) == [.init(name: LatencyLedger.visitorEndToReply, ms: 2500)])
        l.ownerAudioStarted(at: 120)
        l.ownerAudioStarted(at: 120.3)                             // later chunks keep the first time
        #expect(l.audible(at: 121.4, owner: true) == [.init(name: LatencyLedger.ownerAudioToDoor, ms: 1400)])
        #expect(l.audible(at: 125, owner: true).isEmpty)
    }

    @Test func visitorSpeakingFirstCountsBothHopsAndNegativeGapsAreDropped() {
        var l = LatencyLedger()
        l.visitStarted(at: 0)
        l.visitorEnded(at: 2)
        let hops = l.audible(at: 3, owner: false)
        #expect(hops.map(\.name) == [LatencyLedger.pressToGreeting, LatencyLedger.visitorEndToReply])
        l.visitorEnded(at: 10)
        #expect(l.audible(at: 9, owner: false).isEmpty)            // a cut re-report of an earlier sentence
        l.visitEnded()
        #expect(l.audible(at: 20, owner: false).isEmpty)
    }

    @Test func summaryPercentiles() {
        let hops = (1...20).map { LatencyLedger.Hop(name: "x", ms: $0 * 100) }
        let s = LatencyLedger.summary(hops)
        #expect(s.count == 1)
        #expect(s[0].n == 20 && s[0].p50 == 1100 && s[0].p95 == 1900)
    }
}
