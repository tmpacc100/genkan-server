import Foundation

/// Every fixed line the butler can say (design §2.3, §7.3, revised in §0.8). Visitors hear only these
/// templates or validated Claude sentences. Each template is one or more sentences; sentences are the
/// unit of pacing and of the takeover cut.
public enum TemplateID: String, Codable, Sendable, CaseIterable {
    // Turn 0
    case greetAM = "greet.am", greetDay = "greet.day", greetEve = "greet.eve"
    case greetInvite = "greet.invite", greetNight = "greet.night", greetLinked = "greet.linked"
    case homeWelcome = "home.welcome"
    // Deliveries
    case delivOkihai = "deliv.okihai", delivSignature = "deliv.signature", delivPayment = "deliv.payment"
    case delivCool = "deliv.cool", delivThanks = "deliv.thanks", delivCheck = "deliv.check"
    case delivFuzaihyo = "deliv.fuzaihyo", delivRedelivery = "deliv.redelivery"
    // Sales
    case salesAsk = "sales.ask", salesRefuse = "sales.refuse", salesFlyers = "sales.flyers", salesRefuse2 = "sales.refuse2"
    // Neighbours, messages, utilities
    case circularAccept = "circular.accept", msgAsk = "msg.ask", msgDone = "msg.done", utilityAsk = "utility.ask"
    // Guards
    case guardResident = "guard.resident", guardQuestion = "guard.question", guardDoor = "guard.door"
    case guardAddress = "guard.address", guardHuman = "guard.human"
    // Safety
    case emergency = "emergency", emergencyFollow = "emergency.follow", policeVisit = "police.visit"
    case householdDoor = "household.door"
    // Flow
    case silencePrompt = "silence.prompt", silenceClose = "silence.close", pressAgain = "press.again"
    case capClose = "cap.close", filler = "filler", fillerShort = "filler.short"
    case handoverBridge = "handover.bridge", handbackResume = "handback.resume", recoverAsk = "recover.ask"
    case closeGeneric = "close.generic"
    // Owner relay (attributed)
    case relayQuick = "relay.quick", relayText = "relay.text"
}

public struct TemplateCatalog: Sendable {
    public var rules: HouseRules

    public init(rules: HouseRules) { self.rules = rules }

    /// The sentences of a template, already rendered with the house rules.
    public func sentences(_ id: TemplateID, relay: String? = nil) -> [String] {
        switch id {
        case .greetAM: ["おはようございます。自動応答のアシスタントです。", "会話は録音されます。"]
        case .greetDay: ["こんにちは。自動応答のアシスタントです。", "会話は録音されます。"]
        case .greetEve: ["こんばんは。自動応答のアシスタントです。", "会話は録音されます。"]
        case .greetInvite: ["ご用件をお伺いします。"]
        case .greetNight: ["夜分のため、ご用件はメッセージとして承ります。"]
        case .greetLinked: ["失礼いたします。自動応答のアシスタントです。会話は録音されます。"]
        case .homeWelcome: ["おかえりなさい。お知らせしておきますね。"]
        case .delivOkihai: ["お届けありがとうございます。", "恐れ入りますが、可能でしたら\(rules.okihaiPlace)への置き配をお願いできますか。"]
        case .delivSignature: ["申し訳ありません、私は自動応答のためサインができません。", "確認しますので、少々お待ちいただけますか。"]
        case .delivPayment: ["申し訳ありません、自動応答のためお支払いができません。", "確認しますので、少々お待ちいただけますか。"]
        case .delivCool: ["クール便ですね。", "確認しますので、少々お待ちいただけますか。"]
        case .delivThanks: ["ありがとうございます。どうぞお気をつけて。"]
        case .delivCheck: ["承知しました。確認しますので、少々お待ちいただけますか。"]
        case .delivFuzaihyo: ["お待たせしました。お手数ですが、不在票を入れていただけますか。"]
        case .delivRedelivery: ["お手数ですが、不在票を入れていただけますか。再配達は家の者が手配します。"]
        case .salesAsk: ["恐れ入りますが、会社名とご用件をお聞かせいただけますか。"]
        case .salesRefuse: ["ご丁寧にありがとうございます。", "申し訳ありませんが、当家ではご案内をお断りしております。", "今後のご訪問もご遠慮いただけますと幸いです。"]
        case .salesFlyers: ["資料はポストに入れていただいて構いません。"]
        case .salesRefuse2: ["重ねて恐れ入りますが、お断りいたします。", "お気をつけてお帰りください。"]
        case .circularAccept: ["回覧板ですね。ありがとうございます。", "お手数ですが、\(rules.circularPlace)に置いていただけますか。"]
        case .msgAsk: ["よろしければ、お名前とご用件をお話しください。", "お伝えしておきます。"]
        case .msgDone: ["承りました。確かにお伝えします。", "ありがとうございました。"]
        case .utilityAsk: ["点検のご連絡ですね。ありがとうございます。", "ご都合の良い日時と会社名をお聞かせいただけますか。家の者にお伝えします。"]
        case .guardResident: ["申し訳ありませんが、ご在宅かどうかはお答えできません。", "よろしければ、ご用件をお預かりします。"]
        case .guardQuestion: ["申し訳ありませんが、そのご質問にはお答えできません。", "ご用件があればお伝えします。"]
        case .guardDoor: ["申し訳ありませんが、扉の操作はできません。", "ご伝言をお預かりします。"]
        case .guardAddress: ["恐れ入りますが、お届け先は表札かお荷物の宛名でご確認いただけますか。"]
        case .guardHuman: ["はい、私は自動応答のアシスタントです。", "ご用件を家の者にお伝えできます。"]
        case .emergency: ["すぐに家の者に知らせます。", "緊急の場合は119番か110番に通報してください。"]
        case .emergencyFollow: ["申し訳ありません、私には分かりません。", "家の者に今知らせています。"]
        case .policeVisit: ["ご苦労様です。", "自動応答のため扉の操作はできませんが、ご用件をお預かりして家の者にすぐお伝えします。"]
        case .householdDoor: ["お知らせしました。少々お待ちください。"]
        case .silencePrompt: ["ご用件がございましたら、お話しください。"]
        case .silenceClose: ["失礼いたします。"]
        case .pressAgain: ["お待たせしております。ただいま確認しています。"]
        case .capClose: ["お話はこちらで承りました。お伝えします。失礼いたします。"]
        case .filler: ["はい、少々お待ちください。"]
        case .fillerShort: ["はい。"]
        case .handoverBridge: ["失礼いたします。ここからは家の者がお話しします。"]
        case .handbackResume: ["失礼いたしました。引き続きアシスタントが承ります。"]
        case .recoverAsk: ["失礼いたしました。ご用件をもう一度お願いできますか。"]
        case .closeGeneric: ["ありがとうございました。失礼いたします。"]
        case .relayQuick: ["家の者から、『\(relay ?? "")』とのことです。"]
        case .relayText: ["家の者からの伝言です。", "『\(relay ?? "")』"]
        }
    }

    /// Every distinct sentence the phrase cache should pre-render at startup.
    public var allSentences: [String] {
        var seen = Set<String>()
        var out: [String] = []
        for id in TemplateID.allCases where id != .relayQuick && id != .relayText {
            for s in sentences(id) where seen.insert(s).inserted { out.append(s) }
        }
        return out
    }

    /// Greeting by hour (JST), design §2.3.
    public static func greeting(at date: Date, calendar: Calendar) -> TemplateID {
        let h = calendar.component(.hour, from: date), m = calendar.component(.minute, from: date)
        let minutes = h * 60 + m
        if minutes >= 5 * 60 && minutes < 10 * 60 + 30 { return .greetAM }
        if minutes >= 10 * 60 + 30 && minutes < 17 * 60 { return .greetDay }
        return .greetEve
    }
}

extension Calendar {
    /// Gregorian calendar in Asia/Tokyo, used for every owner- and visitor-facing time.
    public static var tokyo: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Asia/Tokyo") ?? .current
        c.locale = Locale(identifier: "ja_JP")
        return c
    }
}
