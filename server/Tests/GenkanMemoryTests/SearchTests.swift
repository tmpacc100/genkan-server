import Foundation
import Testing
@testable import GenkanCore
@testable import GenkanMemory
import GenkanWire

@Suite struct SearchTests {
    // Monday 2026-11-09 15:00 JST
    let now = ISO8601DateFormatter().date(from: "2026-11-09T06:00:00Z")!

    func snapshot(_ id: String, at: Date, role: VisitorRole, company: String?, headline: String, outcome: VisitOutcome, purpose: String? = nil) -> VisitSnapshot {
        var s = VisitSnapshot(id: id, pressedAt: at)
        s.role = role
        s.company = company
        s.headline = headline
        s.outcome = outcome
        s.endedAt = at.addingTimeInterval(40)
        s.phase = .done
        s.line = outcome.phrase
        s.purpose = purpose
        return s
    }

    func store() async throws -> Store {
        let path = NSTemporaryDirectory() + "genkan-test-\(UUID().uuidString).sqlite"
        let st = try Store(path: path)
        let rows: [(VisitSnapshot, String)] = [
            (snapshot("v-yamato-today", at: now.addingTimeInterval(-1800), role: .courier, company: "ヤマト", headline: "配達員・ヤマト", outcome: .okihai),
             "配達員・ヤマト 置き配で対応済み ヤマト運輸です。お荷物のお届けに参りました。"),
            (snapshot("v-yamato-old", at: now.addingTimeInterval(-6 * 86400), role: .courier, company: "ヤマト", headline: "配達員・ヤマト", outcome: .okihai),
             "配達員・ヤマト 置き配で対応済み"),
            (snapshot("v-sales-lastweek", at: ISO8601DateFormatter().date(from: "2026-11-04T05:12:00Z")!, role: .sales, company: "〇〇テレコム",
                      headline: "営業・〇〇テレコム", outcome: .refusedSales, purpose: "光回線のご案内"),
             "営業・〇〇テレコム お断りしました 光回線のご案内で近所を回っております。"),
            (snapshot("v-neighbor", at: now.addingTimeInterval(-2 * 86400), role: .neighbor, company: nil, headline: "ご近所の方", outcome: .circularAccepted),
             "ご近所の方 回覧板を受け取りました 回覧板です。"),
        ]
        for (s, doc) in rows {
            try await st.upsert(s, simulated: true, ownerAway: nil)
            try await st.index(visitId: s.id, document: doc)
        }
        return st
    }

    @Test func recentYamatoDeliveryFoundFirst() async throws {
        let st = try await store()
        let (p, hits) = try await SearchExecutor().run("さっきのヤマトの配達", now: now, store: st)
        #expect(p.companies == ["ヤマト"])
        #expect(p.windowLabel == "さっき")
        #expect(hits.first?.visit.id == "v-yamato-today")
    }

    @Test func lastWeeksSalesman() async throws {
        let st = try await store()
        let (p, hits) = try await SearchExecutor().run("先週来た営業の人", now: now, store: st)
        #expect(p.roles == [.sales])
        #expect(p.windowLabel == "先週")
        #expect(hits.first?.visit.id == "v-sales-lastweek")
        #expect(hits.count == 1)
        #expect(JapaneseDate.render(hits[0].visit.pressedAt!) == "11月4日(水) 14:12")
    }

    @Test func freeTextFallsBackToFullText() async throws {
        let st = try await store()
        let (_, hits) = try await SearchExecutor().run("光回線", now: now, store: st)
        #expect(hits.first?.visit.id == "v-sales-lastweek")
        let (_, circ) = try await SearchExecutor().run("回覧板を持ってきた人", now: now, store: st)
        #expect(circ.first?.visit.id == "v-neighbor")
    }

    @Test func parserWindows() {
        let p = QueryParser()
        let lastWeek = p.parse("先週の配達", now: now)
        #expect(lastWeek.window?.start == ISO8601DateFormatter().date(from: "2026-11-01T15:00:00Z"))   // Mon 11/2 00:00 JST
        #expect(p.parse("昨日の夕方", now: now).hours == 16...19)
        #expect(p.parse("水曜日に来た人", now: now).windowLabel == "水曜日")
        #expect(p.parse("3日前の郵便", now: now).roles.contains(.postal))
    }
}
