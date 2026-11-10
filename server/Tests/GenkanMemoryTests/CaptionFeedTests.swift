import Foundation
import Testing
@testable import GenkanCore
@testable import GenkanMemory
import GenkanWire

/// The Watch's long-poll caption feed must carry a takeover cut made after the sentence was first delivered.
@Suite struct CaptionFeedTests {
    @Test func feedRefreshesTheLastSentencesSoACutReachesTheWatch() async throws {
        let st = try Store(path: NSTemporaryDirectory() + "genkan-feed-\(UUID().uuidString).sqlite")
        let at = Date()
        var ids: [Int] = []
        for (i, text) in ["こんにちは。", "ご用件をお伺いします。", "ヤマト運輸です。", "お届けありがとうございます。"].enumerated() {
            let speaker: Speaker = i == 2 ? .visitor : .butler
            ids.append(try await st.append(UtteranceRecord(visitId: "v1", speaker: speaker, text: text, at: at, sentenceId: "s\(i)")))
        }
        try await st.append(UtteranceRecord(visitId: "v2", speaker: .butler, text: "別の来客", at: at, sentenceId: "x"))

        // Nothing new yet: the last three already sent come back, in order.
        #expect(try await st.captionFeed(visitId: "v1", after: ids[3]).map(\.id) == Array(ids[1...3]))
        // A takeover cuts the last sentence after the Watch saw it; the next poll carries the cut.
        try await st.markCut(visitId: "v1", sentenceId: "s3", heardChars: 4)
        let feed = try await st.captionFeed(visitId: "v1", after: ids[3])
        #expect(feed.last?.cutAtChar == 4)
        // New sentences still arrive after the refreshed ones, and other visits never leak in.
        #expect(try await st.captionFeed(visitId: "v1", after: ids[1]).map(\.id) == ids)
        #expect(try await st.captionFeed(visitId: "v1", after: 0).map(\.id) == ids)
    }
}
