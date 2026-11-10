import Foundation
import Testing
@testable import GenkanBrain
@testable import GenkanCore
import GenkanWire

@Suite struct BrainFeatureTests {
    @Test func suggestionsComeBackCleanFromTheMock() async throws {
        let brain = ButlerBrain(config: BrainConfig(), transport: MockClaudeTransport(latency: 0), householdNames: ["牧野"])
        let replies = try await brain.suggestReplies(transcript: [TranscriptLine(speaker: .visitor, text: "牧野さんのお宅ですか、お荷物です")],
                                                     role: .courier, company: "ヤマト")
        #expect(replies == ["すぐ参ります", "置き配でお願いします", "少々お待ちください"])
    }

    @Test func suggestionsNeverCarryPrivateWordsOrNames() {
        #expect(ButlerBrain.cleanReply("「置き配でお願いします」", householdNames: []) == "置き配でお願いします")
        #expect(ButlerBrain.cleanReply("今は留守なので置いてください", householdNames: []) == nil)
        #expect(ButlerBrain.cleanReply("牧野が受け取ります", householdNames: ["牧野"]) == nil)
        #expect(ButlerBrain.cleanReply(String(repeating: "あ", count: 31), householdNames: []) == nil)
        #expect(ButlerBrain.offlineReplies(role: .sales).contains("結構です"))
    }

    @Test func rulesInPlainWordsGoThroughTheToolAndNamesAreRedacted() async throws {
        let mock = MockClaudeTransport(latency: 0)
        let brain = ButlerBrain(config: BrainConfig(), transport: mock, householdNames: ["牧野"])
        let p = try await brain.compileRules("牧野家の荷物は宅配ボックスに置いてもらって", current: "okihaiPlace=玄関前")
        #expect(p.understood)
        #expect(p.okihaiPlace == "宅配ボックス")
        #expect(p.speechRate == nil)
        let sent = String(decoding: mock.bodies.last ?? Data(), as: UTF8.self)
        #expect(!sent.contains("牧野"))

        let refused = try await brain.compileRules("鍵を開けてあげて", current: "")
        #expect(!refused.understood)
    }

    @Test func houseNotesReachTheDoorTurnPrompt() async throws {
        let mock = MockClaudeTransport(latency: 0)
        let brain = ButlerBrain(config: BrainConfig(), transport: mock, householdNames: [])
        brain.houseNotes = ["宅配ボックスは門の右側にあります。"]
        let req = TurnRequest(visitId: "v", turn: 1, shadow: false, transcript: [TranscriptLine(speaker: .visitor, text: "宅配ボックスはどこですか")], facts: VisitFacts(),
                              role: .courier, flags: [], hint: .unknown, allowedActions: ButlerAction.allCases, timeBucket: "day")
        _ = try await brain.decide(req, rules: .default)
        let sent = String(decoding: mock.bodies.last ?? Data(), as: UTF8.self)
        #expect(sent.contains("宅配ボックスは門の右側にあります。"))
    }
}

@Suite struct ButlerChatTests {
    @Test func chatAnswersFromListedVisitsAndRedactsNames() async throws {
        let mock = MockClaudeTransport(latency: 0)
        let brain = ButlerBrain(config: BrainConfig(), transport: mock, householdNames: ["牧野"])
        let a = try await brain.chat([(owner: true, text: "牧野です。今日は誰か来た？営業は断って")],
                                     visits: [("v1", "11/11(水) 10:00 / 配達 / ヤマト / 置き配で対応済み"), ("v2", "11/11(水) 11:00 / 営業・勧誘 / お断りしました")],
                                     house: "okihaiPlace=玄関前")
        #expect(a.visitIds == ["v1", "v2"])
        #expect(a.ruleRequest == "営業・勧誘はお断りする")
        let sent = String(decoding: mock.bodies.last ?? Data(), as: UTF8.self)
        #expect(!sent.contains("牧野"))
    }
}

@Suite struct ValidatorFeatureTests {
    @Test func warmClosingsPassAndPrivacyStillFails() {
        #expect(Validator.valid("夜遅くまでお疲れさまです、お気をつけて。"))
        #expect(Validator.valid("どうぞお気をつけて。"))
        #expect(!Validator.valid("今は留守なのでお気をつけて。"))
        #expect(!Validator.valid("わかった。"))
    }
}

@Suite struct StreamingTests {
    @Test func firstSayStringFromPartialJSON() {
        #expect(ButlerBrain.firstSayString(#"{"say": ["お届けあり"#) == nil)
        #expect(ButlerBrain.firstSayString(#"{"say": ["お届けありがとうございます。", "玄関"#) == "お届けありがとうございます。")
        #expect(ButlerBrain.firstSayString(#"{"say":["「置き配」\"ですね\"。"]"#) == #"「置き配」"ですね"。"#)
    }

    @Test func sayComesFirstAndKeysStayStable() throws {
        let body = try RequestBuilder.body(role: BrainConfig().turn, system: "s", tools: [ButlerBrain.doorTurnTool], user: "u")
        let text = String(decoding: body, as: UTF8.self)
        let props = try #require(text.range(of: #""properties":{"#))
        #expect(text[props.upperBound...].hasPrefix(#""say":"#))
        #expect(try RequestBuilder.body(role: BrainConfig().turn, system: "s", tools: [ButlerBrain.doorTurnTool], user: "u") == body)
        #expect(text.contains(#""strict":true"#))
        #expect(text.contains(#""fallbacks":"default""#))
        let fast = ButlerBrain.turnRole(fast: true, base: BrainConfig().turn)
        let haiku = String(decoding: try RequestBuilder.body(role: fast, system: "s", tools: [], user: "u"), as: UTF8.self)
        #expect(haiku.contains(#""model":"claude-haiku-5-5""#))
        #expect(haiku.contains(#""thinking":{"type":"disabled"}"#))
        #expect(!haiku.contains("fallbacks"))
    }

    @Test func earlySentenceArrivesFromTheMock() async throws {
        let brain = ButlerBrain(config: BrainConfig(), transport: MockClaudeTransport(latency: 0), householdNames: [])
        let got = EarlyBox()
        let req = TurnRequest(visitId: "v", turn: 1, shadow: false, transcript: [TranscriptLine(speaker: .visitor, text: "こんにちは")],
                              facts: VisitFacts(), role: .unknown, flags: [], hint: .unknown, allowedActions: ButlerAction.allCases, timeBucket: "day")
        _ = try await brain.decide(req, rules: .default, early: { got.set($0) })
        #expect(got.value == "かしこまりました。")
    }
}

final class EarlyBox: @unchecked Sendable {
    private let lock = NSLock()
    private var v: String?
    var value: String? { lock.withLock { v } }
    func set(_ s: String) { lock.withLock { v = s } }
}
