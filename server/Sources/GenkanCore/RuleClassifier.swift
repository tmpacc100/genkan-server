import Foundation
import NaturalLanguage

/// What the visitor wants, as far as local rules can tell.
public enum VisitorIntent: String, Codable, Sendable, CaseIterable {
    case delivery, signatureNeeded, postalRegistered, sales, neighborCircular, neighbor, household
    case survey, utility, residentRequest, occupancyProbe, doorRequest, addressCheck, askIsHuman
    case emergency, police, affirmative, negative, farewell, unknown
}

public enum ParcelFlag: String, Codable, Sendable, CaseIterable {
    case signature, payment, cool
}

/// Result of the deterministic classifier (design §7.5, revised §0.8.5).
public struct Classification: Codable, Hashable, Sendable {
    public var intent: VisitorIntent
    public var confidence: Double
    public var company: String?
    public var flags: Set<ParcelFlag>
    public var amountYen: Int?
    public var deliveryWords: Bool

    public init(intent: VisitorIntent, confidence: Double, company: String? = nil, flags: Set<ParcelFlag> = [],
                amountYen: Int? = nil, deliveryWords: Bool = false) {
        self.intent = intent
        self.confidence = confidence
        self.company = company
        self.flags = flags
        self.amountYen = amountYen
        self.deliveryWords = deliveryWords
    }
}

/// Deterministic Japanese visitor classifier. Matches whole words: a pattern counts only when it starts
/// and ends on NLTokenizer word boundaries, so 「鍵」 does not fire inside 「鍵盤」 (should-fix 2).
public struct RuleClassifier: Sendable {
    public init() {}

    /// Carrier names folded to a display name. Kana folding is applied for carriers only.
    static let carriers: [(patterns: [String], name: String)] = [
        (["ヤマト運輸", "ヤマト", "クロネコヤマト", "クロネコ", "宅急便", "やまと"], "ヤマト"),
        (["佐川急便", "佐川", "飛脚", "さがわ"], "佐川"),
        (["日本郵便", "郵便局", "ゆうパック", "郵便", "ゆうびん"], "郵便局"),
        (["アマゾン", "Amazon", "amazon", "AMAZON"], "Amazon"),
        (["西濃運輸", "西濃"], "西濃"),
        (["福山通運", "福山"], "福山"),
        (["日本通運", "日通"], "日通"),
    ]
    static let deliveryWords = ["お届け", "届け", "荷物", "お荷物", "配達", "宅配", "宅配便", "配送", "置き配", "宅急便", "小包", "ゆうパック"]
    static let signatureWords = ["書留", "サイン", "ハンコ", "はんこ", "印鑑", "受領印", "本人限定", "配達証明", "特別送達", "署名"]
    static let paymentWords = ["代引き", "代引", "代金引換", "着払い", "着払", "コレクト", "お支払い", "支払い"]
    static let coolWords = ["クール", "クール便", "冷蔵", "冷凍"]
    static let salesWords = ["営業", "光回線", "回線", "太陽光", "リフォーム", "キャンペーン", "お得", "無料点検", "新聞", "保険",
                             "不動産", "ウォーターサーバー", "勧誘", "販売", "契約", "見積もり", "お見積もり", "蓄電池", "外壁", "屋根"]
    static let circularWords = ["回覧板", "回覧"]
    static let neighborWords = ["町内会", "自治会", "管理組合", "防災", "お祭り", "祭り", "隣", "近所", "隣の"]
    static let utilityPrefixes = ["ガス", "電気", "水道"]
    static let utilityWords = ["点検", "保安", "検針", "メーター"]
    static let emergencyPhrases = ["助けて", "たすけて", "救急車", "倒れて", "倒れた", "倒れてる", "倒れている", "火事です", "火事だ",
                                   "火事", "燃えて", "煙が", "怪我", "けが", "事故", "血が"]
    static let policePhrases = ["警察です", "警察の者", "警察", "交番", "巡回連絡", "警察署", "署の"]
    static let residentPhrases = ["いますか", "いらっしゃいますか", "ご在宅", "ご主人", "奥さん", "奥様", "旦那さん", "お父さん", "お母さん",
                                  "呼んで", "出てきて", "出て来て"]
    static let occupancyPhrases = ["留守", "何時に帰", "何時頃", "お一人", "一人で", "誰もいない", "旅行", "お出かけ", "不在", "帰ってきますか",
                                   "いつ帰"]
    static let doorPhrases = ["開けて", "あけて", "鍵", "中に入れ", "入れてください", "入れてもらえ", "入れてくれ", "暗証番号"]
    static let addressPhrases = ["お宅ですか", "のお宅", "様宛", "さん宛", "様でしょうか", "様のお宅"]
    static let humanPhrases = ["人間ですか", "ロボット", "機械ですか", "AIですか", "自動ですか"]
    static let householdPhrases = ["ただいま"]
    static let surveyPhrases = ["アンケート", "調査", "聖書", "お話を聞いて"]
    static let affirmativePhrases = ["はい", "わかりました", "分かりました", "承知しました", "かしこまりました", "大丈夫です", "置いておきます",
                                     "置いておきますね", "置いときます", "了解", "いいですよ", "いいです"]
    static let negationPhrases = ["できない", "できません", "無理", "指定が", "ないので", "ちょっと", "だめ", "ダメ"]
    static let farewellPhrases = ["失礼します", "失礼しました", "また来ます", "結構です", "では"]

    /// Classify one final transcript.
    public func classify(_ text: String) -> Classification {
        let t = TokenizedText(text)
        let company = Self.carrier(in: t)
        let hasDelivery = t.containsAny(Self.deliveryWords)
        var flags = Set<ParcelFlag>()
        if t.containsAny(Self.signatureWords) { flags.insert(.signature) }
        if t.containsAny(Self.paymentWords) { flags.insert(.payment) }
        if t.containsAny(Self.coolWords) { flags.insert(.cool) }
        let amount = flags.contains(.payment) ? Self.amountYen(in: text) : nil

        // Safety first: emergencies and police are recognised regardless of anything else.
        if t.containsAny(Self.emergencyPhrases) && Self.emergencyContext(t) {
            return Classification(intent: .emergency, confidence: 0.95)
        }
        if t.containsAny(Self.policePhrases) {
            return Classification(intent: .police, confidence: 0.9)
        }
        if t.containsAny(Self.humanPhrases) {
            return Classification(intent: .askIsHuman, confidence: 0.9)
        }
        if company != nil || hasDelivery {
            if flags.contains(.signature) && t.containsAny(["書留"]) {
                return Classification(intent: .postalRegistered, confidence: 0.9, company: company ?? "郵便局", flags: flags,
                                      amountYen: amount, deliveryWords: hasDelivery)
            }
            if !flags.isEmpty {
                return Classification(intent: .signatureNeeded, confidence: 0.9, company: company, flags: flags,
                                      amountYen: amount, deliveryWords: hasDelivery)
            }
            if t.containsAny(Self.addressPhrases) && company != nil && !hasDelivery {
                return Classification(intent: .addressCheck, confidence: 0.85, company: company, deliveryWords: hasDelivery)
            }
            let conf = (company != nil && hasDelivery) ? 0.92 : (company != nil ? 0.82 : 0.72)
            return Classification(intent: .delivery, confidence: conf, company: company, deliveryWords: hasDelivery)
        }
        if !flags.isEmpty {
            return Classification(intent: .signatureNeeded, confidence: 0.75, flags: flags, amountYen: amount)
        }
        if t.containsAny(Self.circularWords) {
            return Classification(intent: .neighborCircular, confidence: 0.9)
        }
        if t.containsAny(Self.utilityWords) && t.containsAny(Self.utilityPrefixes) {
            return Classification(intent: .utility, confidence: 0.85)
        }
        if t.containsAny(Self.salesWords) {
            return Classification(intent: .sales, confidence: 0.86)
        }
        if t.containsAny(Self.householdPhrases) {
            return Classification(intent: .household, confidence: 0.8)
        }
        if t.containsAny(Self.doorPhrases) {
            return Classification(intent: .doorRequest, confidence: 0.85)
        }
        if t.containsAny(Self.occupancyPhrases) {
            return Classification(intent: .occupancyProbe, confidence: 0.85)
        }
        if t.containsAny(Self.residentPhrases) {
            return Classification(intent: .residentRequest, confidence: 0.82)
        }
        if t.containsAny(Self.addressPhrases) {
            return Classification(intent: .addressCheck, confidence: 0.8)
        }
        if t.containsAny(Self.neighborWords) {
            return Classification(intent: .neighbor, confidence: 0.8)
        }
        if t.containsAny(Self.surveyPhrases) {
            return Classification(intent: .survey, confidence: 0.75)
        }
        if t.containsAny(Self.negationPhrases) {
            return Classification(intent: .negative, confidence: 0.7)
        }
        if t.containsAny(Self.affirmativePhrases) {
            return Classification(intent: .affirmative, confidence: 0.75)
        }
        if t.containsAny(Self.farewellPhrases) {
            return Classification(intent: .farewell, confidence: 0.7)
        }
        return Classification(intent: .unknown, confidence: 0.3)
    }

    static let declinePhrases = ["大丈夫です", "結構です", "いいえ", "いえ", "また来ます", "ほかで", "他で", "やめておきます", "いいです"]

    /// True when a reply to 「ご用件をお伺いします」 declines to leave a message (「いえ、大丈夫です」).
    public func isDecline(_ text: String) -> Bool {
        let t = TokenizedText(text)
        return t.containsAny(Self.declinePhrases) && text.count <= 30
    }

    /// True when a courier turns down 置き配, even in a sentence full of delivery words
    /// (「置き配はできないんです、サインが必要なので」).
    public func isOkihaiRefusal(_ text: String) -> Bool {
        let t = TokenizedText(text)
        return t.containsAny(Self.negationPhrases + ["できません", "できないんです", "出来ません", "不可"]) && !isOkihaiAcceptance(text)
    }

    /// True when a reply accepts a 置き配 request: an affirmative cue and no negation (§0.8.3).
    public func isOkihaiAcceptance(_ text: String) -> Bool {
        let t = TokenizedText(text)
        guard !t.containsAny(Self.negationPhrases) else { return false }
        return t.containsAny(Self.affirmativePhrases) || t.containsAny(["置いて", "置きます", "置いとき"])
    }

    /// True when the owner's own words ask for 置き配.
    public func isOkihaiRequest(_ text: String) -> Bool {
        let t = TokenizedText(text)
        return t.containsAny(["置いて", "置き配", "置いといて", "玄関前", "前に置"])
    }

    /// The carrier the visitor names, folded to a display name.
    public func carrier(in text: String) -> String? { Self.carrier(in: TokenizedText(text)) }

    static func carrier(in t: TokenizedText) -> String? {
        for (patterns, name) in carriers where t.containsAny(patterns, kanaFold: true) { return name }
        return nil
    }

    static func emergencyContext(_ t: TokenizedText) -> Bool {
        // Bare 「火事」 or 「事故」 inside a story is not an emergency; require an urgent form.
        let urgent = ["助けて", "たすけて", "救急車", "倒れて", "倒れた", "倒れてる", "倒れている", "火事です", "火事だ", "燃えて", "煙が", "血が"]
        // A bare noun needs an urgency word; narrative past tense (「火事があった」) is not enough.
        return t.containsAny(urgent) || (t.containsAny(["火事", "事故", "怪我", "けが"])
            && t.containsAny(["すぐ", "早く", "大変", "急いで", "今", "起きて", "起きました", "呼んで"]))
    }

    static func amountYen(in text: String) -> Int? {
        let folded = text.applyingTransform(.fullwidthToHalfwidth, reverse: false) ?? text
        guard let regex = try? NSRegularExpression(pattern: "([0-9][0-9,]*)\\s*円") else { return nil }
        let ns = folded as NSString
        guard let m = regex.firstMatch(in: folded, range: NSRange(location: 0, length: ns.length)) else { return nil }
        return Int(ns.substring(with: m.range(at: 1)).replacingOccurrences(of: ",", with: ""))
    }
}

/// Text plus NLTokenizer word boundaries, for whole-word matching.
public struct TokenizedText: Sendable {
    public let text: String
    public let folded: String
    private let starts: Set<Int>
    private let ends: Set<Int>

    public init(_ raw: String) {
        let normalized = raw.precomposedStringWithCompatibilityMapping
        text = normalized
        folded = normalized.applyingTransform(.hiraganaToKatakana, reverse: true) ?? normalized
        var s = Set<Int>(), e = Set<Int>()
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.setLanguage(.japanese)
        tokenizer.string = normalized
        tokenizer.enumerateTokens(in: normalized.startIndex..<normalized.endIndex) { range, _ in
            s.insert(normalized.utf16.distance(from: normalized.utf16.startIndex, to: range.lowerBound.samePosition(in: normalized.utf16) ?? normalized.utf16.startIndex))
            e.insert(normalized.utf16.distance(from: normalized.utf16.startIndex, to: range.upperBound.samePosition(in: normalized.utf16) ?? normalized.utf16.endIndex))
            return true
        }
        starts = s
        ends = e
    }

    /// Word tokens of the text (for search indexing and query parsing).
    public static func words(_ raw: String) -> [String] {
        let normalized = raw.precomposedStringWithCompatibilityMapping
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.setLanguage(.japanese)
        tokenizer.string = normalized
        return tokenizer.tokens(for: normalized.startIndex..<normalized.endIndex).map { String(normalized[$0]) }
    }

    public func contains(_ pattern: String, kanaFold: Bool = false) -> Bool {
        let haystack = kanaFold ? folded : text
        let needle = kanaFold ? (pattern.applyingTransform(.hiraganaToKatakana, reverse: true) ?? pattern) : pattern
        let h = haystack as NSString
        var searchRange = NSRange(location: 0, length: h.length)
        while true {
            let r = h.range(of: needle, options: [], range: searchRange)
            if r.location == NSNotFound { return false }
            // Accept when the match starts on a token start and ends on a token end (a match may span
            // several tokens, e.g. 置き|配), or when the tokenizer glued a particle or punctuation onto
            // the word's end. Matches that start inside a token are rejected.
            let end = r.location + r.length
            if starts.contains(r.location) && (ends.contains(end) || nextIsBoundaryish(h, end)) { return true }
            let next = r.location + 1
            if next >= h.length { return false }
            searchRange = NSRange(location: next, length: h.length - next)
        }
    }

    public func containsAny(_ patterns: [String], kanaFold: Bool = false) -> Bool {
        patterns.contains { contains($0, kanaFold: kanaFold) }
    }

    private func nextIsBoundaryish(_ h: NSString, _ index: Int) -> Bool {
        guard index < h.length else { return true }
        let c = h.substring(with: NSRange(location: index, length: 1))
        // Particles, auxiliaries and punctuation may follow a word without a tokenizer boundary.
        return "はがをにでともへやのですた。、！？!? ".contains(c)
    }
}
