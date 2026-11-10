import Foundation
import Testing
@testable import GenkanCore

/// The owner hears once when rings cannot reach the butler, and once when they can again; blips stay quiet.
@Suite struct DoorLinkTests {
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func startsDownAndAQuickHelloIsSilent() {
        var link = DoorLink(alertAfter: 90, startingAt: t0)
        #expect(link.isDown)
        #expect(link.tick(at: t0.addingTimeInterval(5)) == nil)
        #expect(link.up(at: t0.addingTimeInterval(6)) == nil)
        #expect(!link.isDown)
    }

    @Test func aLongOutageIsReportedOnceThenItsRecovery() {
        var link = DoorLink(alertAfter: 90, startingAt: t0)
        _ = link.up(at: t0)
        link.down(at: t0.addingTimeInterval(10))
        link.down(at: t0.addingTimeInterval(50))   // a second report keeps the original start
        #expect(link.tick(at: t0.addingTimeInterval(60)) == nil)
        #expect(link.tick(at: t0.addingTimeInterval(100)) == .down)
        #expect(link.tick(at: t0.addingTimeInterval(400)) == nil)
        #expect(link.up(at: t0.addingTimeInterval(10 + 300)) == .restored(minutes: 5))
        // The next outage is a new one.
        link.down(at: t0.addingTimeInterval(1000))
        #expect(link.tick(at: t0.addingTimeInterval(1100)) == .down)
    }

    @Test func aShortBlipIsNeverReported() {
        var link = DoorLink(alertAfter: 90, startingAt: t0)
        _ = link.up(at: t0)
        link.down(at: t0.addingTimeInterval(10))
        #expect(link.tick(at: t0.addingTimeInterval(40)) == nil)
        #expect(link.up(at: t0.addingTimeInterval(45)) == nil)
        #expect(link.tick(at: t0.addingTimeInterval(500)) == nil)
    }
}
