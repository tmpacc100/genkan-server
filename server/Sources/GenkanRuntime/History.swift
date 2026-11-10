import Foundation
import GenkanBrain
import GenkanCore
import GenkanMemory
import GenkanWire

/// Plain-words search (design §8.3, §0.8.8): deterministic cards always; Claude only re-ranks them and adds
/// one sentence; every date and time the owner sees is rendered from the records.
struct Searcher {
    let butler: Butler

    /// The visit as Claude may see it: no face-derived labels (BrainText).
    static func neutral(_ v: VisitDTO) -> String {
        BrainText.line(role: v.role, company: v.company, outcome: v.outcome, fallback: v.line, emergency: v.outcome == .emergencyNotified)
    }

    func search(_ q: String, offline: Bool) async -> SearchResponse {
        let now = Date()
        guard let (parsed, hits) = try? await SearchExecutor().run(q, now: now, store: butler.store) else {
            return SearchResponse(answer: "検索できませんでした。", cards: [], source: .offline)
        }
        var cards = hits.map { h in
            VisitCard(visitId: h.visit.id, at: h.visit.pressedAt ?? now, quietLine: h.visit.quietLine, role: h.visit.role,
                      outcome: h.visit.outcome, snippet: h.visit.summary, hasThumb: true)
        }
        guard !cards.isEmpty else {
            let window = parsed.windowLabel.map { "\($0)の" } ?? ""
            return SearchResponse(answer: "\(window)来訪で該当するものは見つかりませんでした。", cards: [], source: .offline, window: parsed.windowLabel)
        }
        var answer = "\(JapaneseDate.render(cards[0].at))、\(cards[0].quietLine)"
        var source = SearchResponse.Source.offline
        if !offline, butler.brain.available {
            let candidates = hits.prefix(10).map { h in
                (id: h.visit.id, line: "\(JapaneseDate.render(h.visit.pressedAt ?? now)) \(Self.neutral(h.visit)) \(h.visit.summary ?? "")")
            }
            if let r = try? await butler.brain.rerank(query: q, candidates: Array(candidates)), let first = r.ids.first {
                let order = r.ids + cards.map(\.visitId).filter { !r.ids.contains($0) }
                cards.sort { (order.firstIndex(of: $0.visitId) ?? 99) < (order.firstIndex(of: $1.visitId) ?? 99) }
                if let top = cards.first(where: { $0.visitId == first }) {
                    answer = "\(JapaneseDate.render(top.at))、\(top.quietLine)" + (r.sentence.isEmpty ? "" : "。\(r.sentence)")
                }
                source = .claude
            }
        }
        return SearchResponse(answer: answer, cards: cards, source: source, window: parsed.windowLabel)
    }
}

/// 「お出かけ中の来客」 (design §8.4, §0.8.8): one digest per away span when the owner comes home, or at
/// 21:30 if they are still out. Every time, company and outcome is rendered here from the records; Claude
/// writes only the opening sentence and a short note per visit, and the digest is complete without it.
struct NightlySummary {
    let butler: Butler

    static let dayFormat: DateFormatter = {
        let f = DateFormatter()
        f.calendar = .tokyo
        f.timeZone = Calendar.tokyo.timeZone
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    static func dayKey(_ d: Date) -> String { dayFormat.string(from: d) }

    /// The saved digest for a day, or one composed now from that day's away spans.
    func summary(day: String) async throws -> String {
        if let saved = try await butler.store.nightly(day: day) { return saved.text }
        guard let start = Self.dayFormat.date(from: day) else { return "日付が正しくありません。" }
        let spans = try await butler.store.awaySpans(from: start, to: start.addingTimeInterval(86_400))
        guard let first = spans.first, let last = spans.last else { return "この日はお出かけの記録がありません。" }
        return try await compose(from: first.start, to: last.end, useClaude: false).text
    }

    /// Compose (and save) the digest for visits between `from` and `to`.
    func compose(from: Date, to: Date, useClaude: Bool = true) async throws -> AwaySummaryDTO {
        let day = Self.dayKey(from)
        let visits = try await butler.store.visitsBetween(from, to).filter { $0.endedAt != nil }
        let time = DateFormatter()
        time.timeZone = Calendar.tokyo.timeZone
        time.dateFormat = "H:mm"
        let span = "\(time.string(from: from))〜\(time.string(from: to))"
        guard !visits.isEmpty else {
            let text = "お出かけ中（\(span)）の来客はありませんでした。"
            let dto = AwaySummaryDTO(day: day, from: from, to: to, text: text, visitIds: [], actions: [], source: "template")
            try await butler.store.saveNightly(day: day, text: text, visitIds: [])
            return dto
        }
        let refs = visits.enumerated().map { (i, v) in (ref: "v\(i + 1)", visit: v) }
        var opening = "お出かけ中（\(span)）の来客は\(visits.count)件でした。"
        var notes: [String: String] = [:]
        var source = "template"
        if useClaude, butler.brain.available {
            let items = refs.map { r in
                (ref: r.ref, line: Searcher.neutral(r.visit) + (r.visit.parcelLeft == true ? "（荷物あり）" : ""),
                 detail: [r.visit.summary, r.visit.message.map { _ in "伝言あり" }].compactMap { $0 }.joined(separator: " "))
            }
            if let c = try? await butler.brain.awaySummary(items: items) {
                if !c.opening.isEmpty { opening = "\(c.opening)（\(span)、\(visits.count)件）" }
                notes = c.notes
                source = "claude"
            }
        }
        var lines = [opening, ""]
        var actions: [String] = []
        for r in refs {
            let v = r.visit
            let at = time.string(from: v.pressedAt ?? from)
            lines.append("・\(at) \(v.quietLine)" + (v.parcelLeft == true ? "（荷物あり）" : ""))
            if let n = notes[r.ref] { lines.append("　\(n)") }
            switch v.outcome {
            case .fuzaihyo?: actions.append("\(at) \(v.company.map { "\($0)の" } ?? "")不在票 — 再配達の手続きをどうぞ")
            case .messageTaken?, .policeMessage?:
                actions.append("\(at) " + (v.message.map { "来訪者の伝言：『\($0)』" } ?? "伝言があります"))
            case .emergencyNotified?: actions.append("\(at) 緊急の可能性がありました — 記録を確認してください")
            default: break
            }
            if v.parcelLeft == true { actions.append("玄関前に荷物があります（\(at)）") }
        }
        if !actions.isEmpty {
            lines.append("")
            lines.append("お願いしたいこと")
            lines += actions.map { "・\($0)" }
        }
        let text = lines.joined(separator: "\n")
        try await butler.store.saveNightly(day: day, text: text, visitIds: visits.map(\.id))
        return AwaySummaryDTO(day: day, from: from, to: to, text: text, visitIds: visits.map(\.id), actions: actions, source: source)
    }
}

/// Seeds believable history for the simulator (design §12.4 step 3): earlier visits with transcripts,
/// replayed at fixed relative times so search phrases like 「先週来た営業の人」 have something to find.
struct Seeder {
    let butler: Butler

    struct Seed {
        var id: String
        var daysAgo: Int
        var hour: Int
        var minute: Int
        var role: VisitorRole
        var company: String?
        var headline: String
        var outcome: VisitOutcome
        var purpose: String?
        var lines: [(Speaker, String)]
    }

    func seed() async throws -> Int {
        let cal = Calendar.tokyo
        let now = Date()
        let weekday = cal.component(.weekday, from: now)              // 1 = Sunday
        let daysToLastWednesday = ((weekday - 4 + 7) % 7) + 7          // Wednesday of the previous week
        let seeds = [
            Seed(id: "seed-yamato-1", daysAgo: 7, hour: 18, minute: 10, role: .courier, company: "ヤマト", headline: "配達員・ヤマト",
                 outcome: .okihai, purpose: "荷物の配達",
                 lines: [(.butler, "こんばんは。自動応答のアシスタントです。"), (.visitor, "ヤマト運輸です。お荷物のお届けに参りました。"),
                         (.butler, "恐れ入りますが、可能でしたら玄関前への置き配をお願いできますか。"), (.visitor, "はい、玄関前に置いておきますね。")]),
            Seed(id: "seed-sales-1", daysAgo: daysToLastWednesday, hour: 14, minute: 12, role: .sales, company: "〇〇テレコム", headline: "営業・〇〇テレコム",
                 outcome: .refusedSales, purpose: "光回線のご案内",
                 lines: [(.visitor, "光回線のご案内で近所を回っております。"), (.butler, "恐れ入りますが、会社名とご用件をお聞かせいただけますか。"),
                         (.visitor, "〇〇テレコムと申します。お得なプランのご紹介です。"), (.butler, "申し訳ありませんが、当家ではご案内をお断りしております。")]),
            Seed(id: "seed-neighbor-1", daysAgo: 2, hour: 10, minute: 40, role: .neighbor, company: nil, headline: "ご近所の方",
                 outcome: .circularAccepted, purpose: "回覧板",
                 lines: [(.visitor, "隣の鈴木です。回覧板をお持ちしました。"), (.butler, "回覧板ですね。ありがとうございます。")]),
            Seed(id: "seed-stranger-1", daysAgo: 6, hour: 13, minute: 20, role: .unknown, company: nil, headline: "来客",
                 outcome: .messageTaken, purpose: "道を尋ねたい",
                 lines: [(.visitor, "すみません、この辺りに公民館はありますか。"), (.butler, "よろしければ、お名前とご用件をお話しください。")]),
        ]
        for s in seeds {
            let day = cal.date(byAdding: .day, value: -s.daysAgo, to: cal.startOfDay(for: now))!
            let at = cal.date(bySettingHour: s.hour, minute: s.minute, second: 0, of: day)!
            var snap = VisitSnapshot(id: s.id, pressedAt: at)
            snap.role = s.role
            snap.company = s.company
            snap.headline = s.headline
            snap.outcome = s.outcome
            snap.line = s.outcome.phrase
            snap.phase = .done
            snap.purpose = s.purpose
            snap.endedAt = at.addingTimeInterval(45)
            try await butler.store.upsert(snap, simulated: true, ownerAway: true)
            if try await butler.store.utterances(visitId: s.id, after: 0).isEmpty {
                for (i, l) in s.lines.enumerated() {
                    try await butler.store.append(UtteranceRecord(visitId: s.id, speaker: l.0, text: l.1, at: at.addingTimeInterval(Double(i) * 6)))
                }
            }
            try await butler.store.setSummary(s.id, snap.quietLine)
            try await butler.store.index(visitId: s.id, document: ([snap.quietLine, s.headline, s.company ?? "", s.purpose ?? ""] + s.lines.map(\.1)).joined(separator: " "))
        }
        return seeds.count
    }
}
