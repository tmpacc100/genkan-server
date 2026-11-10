import Foundation
import GenkanCore
import GenkanWire
import NaturalLanguage

/// Japanese text helpers for indexing and queries (design §8.2): NLTokenizer segmentation, NFKC and
/// katakana→hiragana folding applied identically to documents and queries.
public enum JapaneseText {
    public static func fold(_ s: String) -> String {
        let n = s.precomposedStringWithCompatibilityMapping.lowercased()
        return n.applyingTransform(.hiraganaToKatakana, reverse: true) ?? n
    }

    public static func indexWords(_ s: String) -> [String] {
        TokenizedText.words(s).map(fold).filter { w in !w.isEmpty && w.unicodeScalars.contains { CharacterSet.alphanumerics.contains($0) } }
    }

    /// Words that carry no search meaning (particles, auxiliaries, generic nouns, §0.8.8).
    static let stopwords: Set<String> = Set(["の", "は", "が", "を", "に", "で", "と", "も", "へ", "や", "か", "な", "ね", "よ", "た", "だ", "です",
        "ます", "した", "して", "する", "し", "来", "来た", "来る", "き", "きた", "くる", "人", "ひと", "方", "かた", "こと", "もの", "とき", "時",
        "ある", "いる", "いた", "あった", "いつ", "誰", "だれ", "何", "なに", "どこ", "ってい", "って", "という", "その", "あの", "この", "教えて",
        "見せて", "探して", "ください", "ん", "お", "ご", "てい", "て", "い", "う", "さん", "様", "訪問", "来客", "来訪"].map(fold))

    public static func contentTerms(_ s: String) -> [String] {
        TokenizedText.words(s).map(fold).filter { !$0.isEmpty && !stopwords.contains($0) && $0.unicodeScalars.contains { CharacterSet.alphanumerics.contains($0) } }
    }
}

/// A plain-words query understood locally (design §8.3 with the soft windows of §0.8.8).
public struct ParsedQuery: Sendable, Equatable {
    public var window: DateInterval?
    public var softWindow: DateInterval?
    public var windowLabel: String?
    public var hours: ClosedRange<Int>?
    public var roles: Set<VisitorRole> = []
    public var companies: Set<String> = []
    public var outcomes: Set<VisitOutcome> = []
    public var terms: [String] = []
}

public struct QueryParser: Sendable {
    public let calendar: Calendar

    public init(calendar: Calendar = .tokyo) { self.calendar = calendar }

    public func parse(_ q: String, now: Date) -> ParsedQuery {
        var p = ParsedQuery()
        let t = TokenizedText(q)
        let startOfToday = calendar.startOfDay(for: now)
        func day(_ offset: Int) -> Date { calendar.date(byAdding: .day, value: offset, to: startOfToday)! }
        func set(_ from: Date, _ to: Date, _ label: String, soft: TimeInterval = 0) {
            p.window = DateInterval(start: from, end: max(from, to))
            p.softWindow = DateInterval(start: from.addingTimeInterval(-soft), end: max(from, to).addingTimeInterval(soft))
            p.windowLabel = label
        }
        if t.containsAny(["さっき", "先ほど", "さきほど", "今さっき", "ついさっき"]) {
            set(now.addingTimeInterval(-3 * 3600), now, "さっき", soft: 3 * 3600)
        } else if t.containsAny(["今朝"]) {
            set(day(0).addingTimeInterval(5 * 3600), day(0).addingTimeInterval(11 * 3600), "今朝", soft: 3600)
        } else if t.containsAny(["今日", "きょう", "本日"]) {
            set(day(0), now, "今日")
        } else if t.containsAny(["一昨日", "おととい"]) {
            set(day(-2), day(-1), "おととい", soft: 6 * 3600)
        } else if t.containsAny(["昨日", "きのう"]) {
            set(day(-1), day(0), "昨日", soft: 6 * 3600)
        } else if t.containsAny(["先週"]) {
            let weekday = calendar.component(.weekday, from: now)          // 1 = Sunday
            let thisMonday = day(-((weekday + 5) % 7))
            set(calendar.date(byAdding: .day, value: -7, to: thisMonday)!, thisMonday, "先週", soft: 86400)
        } else if t.containsAny(["今週"]) {
            let weekday = calendar.component(.weekday, from: now)
            set(day(-((weekday + 5) % 7)), now, "今週", soft: 86400)
        } else if t.containsAny(["先月"]) {
            let comps = calendar.dateComponents([.year, .month], from: now)
            let thisMonth = calendar.date(from: comps)!
            set(calendar.date(byAdding: .month, value: -1, to: thisMonth)!, thisMonth, "先月", soft: 2 * 86400)
        } else if t.containsAny(["今月"]) {
            set(calendar.date(from: calendar.dateComponents([.year, .month], from: now))!, now, "今月")
        } else if let n = Self.daysAgo(q) {
            set(day(-n), day(-n + 1), "\(n)日前", soft: 6 * 3600)
        } else if let wd = Self.weekday(t) {
            let today = calendar.component(.weekday, from: now)
            var back = (today - wd + 7) % 7
            if back == 0 { back = 7 }
            set(day(-back), day(-back + 1), "\(Self.weekdayNames[wd - 1])曜日", soft: 6 * 3600)
        }
        if t.containsAny(["午前", "朝"]) { p.hours = 5...11 }
        else if t.containsAny(["午後", "昼"]) { p.hours = 12...17 }
        else if t.containsAny(["夕方"]) { p.hours = 16...19 }
        else if t.containsAny(["夜", "夜中"]) { p.hours = 19...23 }

        let roleWords: [(VisitorRole, [String])] = [
            (.sales, ["営業", "セールス", "勧誘", "売り込み", "販売"]),
            (.courier, ["配達", "宅配", "荷物", "宅急便", "配送", "置き配", "配達員", "運送"]),
            (.postal, ["郵便", "書留", "郵便局"]),
            (.neighbor, ["回覧板", "近所", "ご近所", "町内会", "隣"]),
            (.household, ["家族", "息子", "娘", "妻", "夫", "母", "父", "子ども", "子供"]),
            (.police, ["警察", "お巡りさん"]),
            (.utility, ["点検", "検針", "ガス", "水道"]),
            (.stranger, ["知らない", "見知らぬ", "不審"]),
        ]
        for (role, words) in roleWords where t.containsAny(words) { p.roles.insert(role) }
        if p.roles.contains(.postal) { p.roles.insert(.courier) }
        let companyWords: [(String, [String])] = [
            ("ヤマト", ["ヤマト", "クロネコ", "やまと"]), ("佐川", ["佐川", "さがわ"]), ("郵便局", ["郵便局", "日本郵便", "ゆうパック"]),
            ("Amazon", ["Amazon", "アマゾン", "amazon"]), ("西濃", ["西濃"]), ("福山", ["福山"]),
        ]
        for (company, words) in companyWords where t.containsAny(words, kanaFold: true) { p.companies.insert(company) }
        if !p.companies.isEmpty { p.roles.insert(.courier) }
        let outcomeWords: [(VisitOutcome, [String])] = [
            (.okihai, ["置き配"]), (.refusedSales, ["断った", "お断り", "断り"]), (.messageTaken, ["伝言", "メッセージ"]),
            (.fuzaihyo, ["不在票"]), (.circularAccepted, ["回覧板"]), (.ownerHandled, ["自分で", "代わった"]),
        ]
        for (o, words) in outcomeWords where t.containsAny(words) { p.outcomes.insert(o) }
        let timeWords: Set<String> = Set(["さっき", "先ほど", "今朝", "今日", "昨日", "一昨日", "先週", "今週", "先月", "今月", "午前", "午後",
                                          "夕方", "夜", "朝", "昼"].map(JapaneseText.fold))
        p.terms = JapaneseText.contentTerms(q).filter { !timeWords.contains($0) }
        return p
    }

    static let weekdayNames = ["日", "月", "火", "水", "木", "金", "土"]

    static func weekday(_ t: TokenizedText) -> Int? {
        for (i, n) in weekdayNames.enumerated() where t.containsAny(["\(n)曜", "\(n)曜日"]) { return i + 1 }
        return nil
    }

    static func daysAgo(_ q: String) -> Int? {
        guard let r = try? NSRegularExpression(pattern: "([0-9０-９一二三四五六七]+)日前") else { return nil }
        let ns = q as NSString
        guard let m = r.firstMatch(in: q, range: NSRange(location: 0, length: ns.length)) else { return nil }
        let s = ns.substring(with: m.range(at: 1)).applyingTransform(.fullwidthToHalfwidth, reverse: false) ?? ""
        let kanji: [String: Int] = ["一": 1, "二": 2, "三": 3, "四": 4, "五": 5, "六": 6, "七": 7]
        return Int(s) ?? kanji[s]
    }
}

/// Deterministic search (the offline path; also the candidate set Claude re-ranks online).
public struct SearchExecutor: Sendable {
    public let parser: QueryParser

    public init(parser: QueryParser = QueryParser()) { self.parser = parser }

    public struct Hit: Sendable {
        public var visit: VisitDTO
        public var score: Double
    }

    public func run(_ q: String, now: Date, store: Store, limit: Int = 10) async throws -> (ParsedQuery, [Hit]) {
        let p = parser.parse(q, now: now)
        let from = p.softWindow?.start ?? now.addingTimeInterval(-90 * 86400)
        let to = p.softWindow?.end ?? now.addingTimeInterval(60)
        let candidates = try await store.visitsBetween(from, to).filter { $0.endedAt != nil }
        let textScores = p.terms.isEmpty ? [:] : try await store.textHits(p.terms)
        var hits: [Hit] = []
        for v in candidates {
            var score = 0.0
            var structured = false
            if !p.roles.isEmpty {
                guard p.roles.contains(v.role) else { continue }
                score += 3
                structured = true
            }
            if !p.companies.isEmpty {
                guard let c = v.company, p.companies.contains(c) else { continue }
                score += 3
                structured = true
            }
            if !p.outcomes.isEmpty, let o = v.outcome, p.outcomes.contains(o) { score += 2; structured = true }
            if let hours = p.hours, let at = v.pressedAt {
                let h = parser.calendar.component(.hour, from: at)
                score += hours.contains(h) ? 1.5 : -1
            }
            if let w = p.window, let at = v.pressedAt { score += w.contains(at) ? 2 : 0.5 }
            let text = textScores[v.id] ?? 0
            score += min(3, text)
            if !structured && text == 0 && !p.terms.isEmpty && p.window == nil { continue }
            if let at = v.pressedAt { score += max(0, 1 - now.timeIntervalSince(at) / (30 * 86400)) }
            hits.append(Hit(visit: v, score: score))
        }
        hits.sort { $0.score == $1.score ? ($0.visit.pressedAt ?? .distantPast) > ($1.visit.pressedAt ?? .distantPast) : $0.score > $1.score }
        return (p, Array(hits.prefix(limit)))
    }
}

/// Owner-facing date rendering from records (never from model text, §0.8.8).
public enum JapaneseDate {
    public static func render(_ d: Date, calendar: Calendar = .tokyo) -> String {
        let c = calendar.dateComponents([.month, .day, .weekday, .hour, .minute], from: d)
        let wd = QueryParser.weekdayNames[(c.weekday ?? 1) - 1]
        return String(format: "%d月%d日(%@) %d:%02d", c.month ?? 0, c.day ?? 0, wd, c.hour ?? 0, c.minute ?? 0)
    }
}
