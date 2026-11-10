import Foundation
import Testing
@testable import GenkanMemory

/// Wi-Fi samples and outages are stored, pruned and summarised per hour (`genkanctl wifi`).
@Suite struct LinkSampleTests {
    @Test func storedSummarisedAndPruned() async throws {
        let st = try Store(path: NSTemporaryDirectory() + "genkan-link-\(UUID().uuidString).sqlite")
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)   // 2027-01-15 17:00 JST
        for (i, v) in [-60, -70, -65].enumerated() {
            try await st.recordLinkSample(kind: "wifi", value: v, at: t0.addingTimeInterval(Double(i) * 60))
        }
        try await st.recordLinkSample(kind: "offline", value: 0, at: t0.addingTimeInterval(600))
        try await st.recordLinkSample(kind: "online", value: 0, at: t0.addingTimeInterval(780))
        try await st.recordLinkSample(kind: "offline", value: 0, at: t0.addingTimeInterval(900))

        let samples = try await st.linkSamples(since: t0.addingTimeInterval(-1))
        #expect(samples.count == 6)
        let text = LinkReport.render(samples)
        #expect(text.contains("n=3  min -70  median -65  max -60"))
        #expect(text.contains("for 3 min"))
        #expect(text.contains("still offline"))

        try await st.pruneLinkSamples(before: t0.addingTimeInterval(700))
        #expect(try await st.linkSamples(since: t0.addingTimeInterval(-1)).count == 2)
    }
}
