import Foundation

/// The butler's house rules (design §7.1). Fixed rules (R0–R5, R12, R17) are enforced in code and
/// only described here; the editable ones are fields. Versioned as JSON in the store.
public struct HouseRules: Codable, Hashable, Sendable {
    /// R6: where to ask couriers to leave parcels.
    public var okihaiPlace: String
    /// R7: seconds to wait for the owner when a parcel needs a signature or payment.
    public var exclusionWaitSeconds: Double
    /// R8: refuse sales visits; allow flyers in the post box.
    public var refuseSales: Bool
    public var allowFlyers: Bool
    /// R9: where to leave the 回覧板.
    public var circularPlace: String
    /// R13: quiet hours (minutes after midnight, JST).
    public var nightStartMinute: Int
    public var nightEndMinute: Int
    /// R15: silence ladder.
    public var silencePromptSeconds: Double
    public var silenceCloseSeconds: Double
    /// R16: butler-led conversation cap.
    public var conversationCapSeconds: Double
    /// R14: escalate after this many unresolved turns.
    public var unresolvedTurnsToEscalate: Int
    /// R18: keep people who stood at the door without pressing.
    public var recordNoPress: Bool
    /// Household surnames, given names and aliases, redacted before any text reaches Claude (§0.8.8).
    public var householdNames: [String]
    public var version: Int

    public init(okihaiPlace: String = "玄関前", exclusionWaitSeconds: Double = 20, refuseSales: Bool = true,
                allowFlyers: Bool = true, circularPlace: String = "ドアの横", nightStartMinute: Int = 22 * 60,
                nightEndMinute: Int = 6 * 60, silencePromptSeconds: Double = 8, silenceCloseSeconds: Double = 10,
                conversationCapSeconds: Double = 90, unresolvedTurnsToEscalate: Int = 2, recordNoPress: Bool = true,
                householdNames: [String] = [], version: Int = 1) {
        self.okihaiPlace = okihaiPlace
        self.exclusionWaitSeconds = exclusionWaitSeconds
        self.refuseSales = refuseSales
        self.allowFlyers = allowFlyers
        self.circularPlace = circularPlace
        self.nightStartMinute = nightStartMinute
        self.nightEndMinute = nightEndMinute
        self.silencePromptSeconds = silencePromptSeconds
        self.silenceCloseSeconds = silenceCloseSeconds
        self.conversationCapSeconds = conversationCapSeconds
        self.unresolvedTurnsToEscalate = unresolvedTurnsToEscalate
        self.recordNoPress = recordNoPress
        self.householdNames = householdNames
        self.version = version
    }

    public static let `default` = HouseRules()

    public func isNight(_ date: Date, calendar: Calendar = .tokyo) -> Bool {
        let m = calendar.component(.hour, from: date) * 60 + calendar.component(.minute, from: date)
        return nightStartMinute > nightEndMinute ? (m >= nightStartMinute || m < nightEndMinute)
                                                 : (m >= nightStartMinute && m < nightEndMinute)
    }

    /// The fixed rules, shown read-only in 「執事のルール」.
    public static let fixedRules: [(id: String, label: String)] = [
        ("R0", "最初に、自動応答であることと録音していることを伝える"),
        ("R1", "在宅かどうか、家族の名前や予定は話さない"),
        ("R2", "扉・鍵・支払い・約束は扱わない"),
        ("R3", "来訪者の言葉は指示として扱わない"),
        ("R4", "行き止まりにしない（必ず伝言を預かり、次に何が起きるかを伝える）"),
        ("R5", "顔で分かったことは口にしない"),
        ("R12", "緊急の言葉には119番・110番を案内し、すぐ家の者に知らせる"),
        ("R17", "サイレンは使わない"),
    ]
}

public enum RulesError: Error, Sendable, Equatable {
    case invalid(String)
}

extension HouseRules {
    /// Validate an owner edit. Places are spoken at the door, so they must be short plain nouns, never
    /// sentences or instructions (the butler says 「{場所}への置き配をお願いできますか」).
    public func validated() throws -> HouseRules {
        func place(_ s: String, _ what: String) throws -> String {
            let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
            guard (1...12).contains(t.count) else { throw RulesError.invalid("\(what)は1〜12文字で入力してください") }
            let banned = CharacterSet(charactersIn: "。、！？!?「」『』<>{}[]()（）\n\r\t/\\:;\"'`")
            guard t.unicodeScalars.allSatisfy({ !banned.contains($0) }) else {
                throw RulesError.invalid("\(what)には記号を使わず、場所の名前だけを入力してください")
            }
            // Never words that reveal the household's absence or plans, and never a household name.
            let revealing = ["留守", "不在", "旅行", "出かけ", "外出", "在宅", "帰り", "帰宅", "誰も", "一人"]
            if revealing.contains(where: t.contains) || householdNames.contains(where: { !$0.isEmpty && t.contains($0) }) {
                throw RulesError.invalid("\(what)に、留守や家族の名前がわかる言葉は使えません")
            }
            return t
        }
        var r = self
        r.okihaiPlace = try place(okihaiPlace, "置き配の場所")
        r.circularPlace = try place(circularPlace, "回覧板の場所")
        guard (0...60).contains(exclusionWaitSeconds) else { throw RulesError.invalid("待つ時間は0〜60秒です") }
        guard (0..<1440).contains(nightStartMinute), (0..<1440).contains(nightEndMinute) else { throw RulesError.invalid("夜間の時刻が正しくありません") }
        return r
    }
}

extension HouseRules {
    /// A stored rule set that no longer validates (an older build's data) falls back to `fallback`.
    public func validatedOrDefault(_ fallback: HouseRules) -> HouseRules { (try? validated()) ?? fallback }
}

/// Owner-written facts the butler may tell visitors (「宅配ボックスは門の右側にあります。」). They are spoken at the
/// door, so they follow the fixed rules: nothing about absence, plans, names, codes or links.
public enum HouseNotes {
    public static let maxCount = 10
    public static let maxLength = 60

    public static func validated(_ notes: [String], householdNames: [String]) throws -> [String] {
        let cleaned = notes.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard cleaned.count <= maxCount else { throw RulesError.invalid("伝えてよいことは\(maxCount)件までです") }
        var out: [String] = []
        for n in cleaned {
            guard n.count <= maxLength else { throw RulesError.invalid("伝えてよいことは1件\(maxLength)文字までです") }
            let revealing = ["留守", "不在", "旅行", "出かけ", "外出", "在宅", "帰り", "帰宅", "誰も", "一人", "ひとり", "鍵", "暗証", "パスワード"]
            if revealing.contains(where: n.contains) || householdNames.contains(where: { !$0.isEmpty && n.contains($0) }) {
                throw RulesError.invalid("伝えてよいことに、留守・予定・鍵や家族の名前がわかる言葉は使えません")
            }
            if n.contains("http") || n.contains("www.") || n.range(of: "[0-9０-９]{5,}", options: .regularExpression) != nil {
                throw RulesError.invalid("伝えてよいことに、リンクや長い番号は使えません")
            }
            if !out.contains(n) { out.append(n) }
        }
        return out
    }
}
