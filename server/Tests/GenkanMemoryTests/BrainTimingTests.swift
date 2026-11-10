import Foundation
import Testing
@testable import GenkanMemory

/// A turn cancelled because newer speech superseded it is neither a success nor a failure in `genkanctl latency`.
@Suite struct BrainTimingTests {
    @Test func cancelledCallsAreKeptApartFromFailures() async throws {
        let st = try Store(path: NSTemporaryDirectory() + "genkan-timing-\(UUID().uuidString).sqlite")
        func record(_ response: String, ok: Bool) async throws {
            try await st.recordBrainCall(visitId: "v1", role: "turn", model: "m", effort: "low", request: "{}", response: response,
                                         ttftMs: ok ? 900 : -1, totalMs: 1200, ok: ok)
        }
        try await record("{}", ok: true)
        try await record("cancelled", ok: false)
        try await record("CancellationError()", ok: false)   // rows written before the label existed
        try await record("timeout", ok: false)

        let rows = try await st.brainTimings(since: Date(timeIntervalSinceNow: -60))
        #expect(rows.filter(\.ok).count == 1)
        #expect(rows.filter(\.cancelled).count == 2)
        #expect(rows.filter { !$0.ok && !$0.cancelled }.count == 1)
    }
}
