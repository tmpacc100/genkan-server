import Foundation
import Testing
@testable import GenkanCore
@testable import GenkanMemory
import GenkanWire

/// genkand finds the visits a restart left open, and when each was last active (design §5.7).
@Suite struct OpenVisitsTests {
    @Test func openVisitsAndTheirLastEvent() async throws {
        let st = try Store(path: NSTemporaryDirectory() + "genkan-open-\(UUID().uuidString).sqlite")
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        var open = VisitSnapshot(id: "v-open", pressedAt: t0)
        open.role = .courier
        var done = VisitSnapshot(id: "v-done", pressedAt: t0.addingTimeInterval(-600))
        done.endedAt = t0.addingTimeInterval(-500)
        done.outcome = .okihai
        try await st.upsert(open, simulated: true, ownerAway: nil)
        try await st.upsert(done, simulated: true, ownerAway: nil)
        try await st.appendEvent(visitId: "v-open", mono: 1, wall: t0.addingTimeInterval(3), kind: "input", body: "{}")
        try await st.appendEvent(visitId: "v-open", mono: 2, wall: t0.addingTimeInterval(42), kind: "input", body: "{}")

        let found = try await st.openVisits()
        #expect(found.map(\.id) == ["v-open"])
        #expect(found.first?.role == .courier)
        #expect(try await st.lastEventWall(visitId: "v-open") == t0.addingTimeInterval(42))
        #expect(try await st.lastEventWall(visitId: "v-none") == nil)

        // Closing it removes it from the list.
        var closed = found[0]
        closed.endedAt = t0.addingTimeInterval(42)
        closed.outcome = .interrupted
        try await st.upsert(closed, simulated: true, ownerAway: nil)
        #expect(try await st.openVisits().isEmpty)
    }
}
