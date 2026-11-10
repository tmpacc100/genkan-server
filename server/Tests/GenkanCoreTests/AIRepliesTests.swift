import Foundation
import Testing
@testable import GenkanCore
import GenkanWire

/// AI応対: every visitor turn goes to Claude, whose own words are spoken; templates only cover a miss.
@Suite struct AIRepliesTests {
    func started() -> Harness {
        var h = Harness()
        h.r.env.aiReplies = true
        h.send(.person(on: true))
        h.play(h.send(.press(on: true)))
        return h
    }

    static func turn(_ fx: [VisitEffect]) -> TurnRequest? {
        fx.compactMap { e -> TurnRequest? in if case .requestTurn(let r) = e { return r }; return nil }.first
    }

    @Test func aConfidentCourierLineStillGoesToClaude() throws {
        var h = started()
        let fx = h.send(.speech(.final(text: "ヤマト運輸です。お荷物のお届けです。", confidence: 0.97)), after: 2)
        let req = try #require(Self.turn(fx))
        #expect(!req.shadow)
        #expect(req.hint == .delivery)
        #expect(Harness.spoken(fx).isEmpty, "no template before Claude answers")
        let said = ["ヤマト運輸さん、お届けありがとうございます。", "宅配ボックスに入れていただけますか？"]
        let d = Decision(intent: .delivery, action: .requestOkihai, say: said, facts: VisitFacts(company: "ヤマト運輸"))
        let reply = h.send(.brain(.decision(turn: req.turn, d)), after: 3)
        #expect(Harness.spoken(reply) == said)
        #expect(h.r.state.current?.okihaiRequested == true)
    }

    @Test func goodbyesAreAnsweredByClaudeOnceThenLeftAlone() throws {
        var h = started()
        let first = h.send(.speech(.final(text: "回覧板を持ってきました", confidence: 0.95)), after: 2)
        let r1 = try #require(Self.turn(first))
        h.play(h.send(.brain(.decision(turn: r1.turn, Decision(intent: .neighborCircular, action: .acceptCircular,
                                                               say: ["回覧板ありがとうございます。ドアの横にお願いします。"], facts: VisitFacts()))), after: 3))
        let bye = h.send(.speech(.final(text: "はい、わかりました。失礼します", confidence: 0.95)), after: 2)
        let r2 = try #require(Self.turn(bye))
        h.play(h.send(.brain(.decision(turn: r2.turn, Decision(intent: .farewell, action: .closeThanks,
                                                               say: ["ご丁寧にありがとうございます。お気をつけて。"], facts: VisitFacts()))), after: 3))
        let again = h.send(.speech(.final(text: "はい", confidence: 0.95)), after: 1)
        #expect(Self.turn(again) == nil)
        #expect(Harness.spoken(again).isEmpty)
    }

    @Test func aMissFallsBackToTheStandardLine() throws {
        var h = started()
        let fx = h.send(.speech(.final(text: "佐川急便です。お荷物です。", confidence: 0.95)), after: 2)
        let req = try #require(Self.turn(fx))
        let miss = h.send(.brain(.miss(turn: req.turn, reason: "timeout")), after: 7)
        #expect(Harness.spoken(miss).contains { $0.contains("置き配をお願いできますか") })
    }

    @Test func emergenciesStayDeterministic() {
        var h = started()
        let fx = h.send(.speech(.final(text: "助けてください！人が倒れています！", confidence: 0.95)), after: 2)
        #expect(Self.turn(fx) == nil)
        #expect(Harness.spoken(fx).contains("緊急の場合は119番か110番に通報してください。"))
    }

    @Test func freeRepliesDoNotEscalateInAIMode() throws {
        var h = started()
        for i in 0..<3 {
            let fx = h.send(.speech(.final(text: "この辺に公園はありますか \(i)", confidence: 0.8)), after: 2)
            let r = try #require(Self.turn(fx))
            let out = h.send(.brain(.decision(turn: r.turn, Decision(intent: .unknown, action: .freeReply,
                                                                     say: ["申し訳ありません、私には分かりかねます。"], facts: VisitFacts()))), after: 3)
            h.play(out)
        }
        #expect(h.r.state.current?.snap.phase != .needsOwner)
    }
}

/// Claude's first sentence is spoken while the rest of the decision is still streaming.
@Suite struct EarlySentenceTests {
    func deciding() throws -> (Harness, TurnRequest) {
        var h = Harness()
        h.r.env.aiReplies = true
        h.send(.person(on: true))
        h.play(h.send(.press(on: true)))
        let fx = h.send(.speech(.final(text: "ヤマト運輸です。お荷物です。", confidence: 0.95)), after: 2)
        let req = try #require(AIRepliesTests.turn(fx))
        return (h, req)
    }

    @Test func earlySentenceIsSpokenAndNotRepeated() throws {
        var (h, req) = try deciding()
        let early = h.send(.brain(.early(turn: req.turn, sentence: "お届けありがとうございます。")), after: 1.2)
        #expect(Harness.spoken(early) == ["お届けありがとうございます。"])
        #expect(early.contains(.cancel(.filler)))
        let d = Decision(intent: .delivery, action: .requestOkihai,
                         say: ["お届けありがとうございます。", "玄関前に置いていただけますか？"], facts: VisitFacts())
        let rest = h.send(.brain(.decision(turn: req.turn, d)), after: 0.8)
        #expect(Harness.spoken(rest) == ["玄関前に置いていただけますか？"])
        #expect(h.r.state.current?.okihaiRequested == true)
    }

    @Test func noTemplateOnTopOfAnEarlySentence() throws {
        var (h, req) = try deciding()
        h.send(.brain(.early(turn: req.turn, sentence: "お届けありがとうございます。")), after: 1)
        let d = Decision(intent: .delivery, action: .requestOkihai, say: ["お届けありがとうございます。"], facts: VisitFacts())
        let rest = h.send(.brain(.decision(turn: req.turn, d)), after: 0.5)
        #expect(Harness.spoken(rest).isEmpty)
        // A miss after the early sentence listens instead of adding a template.
        var (g, r2) = try deciding()
        g.send(.brain(.early(turn: r2.turn, sentence: "お届けありがとうございます。")), after: 1)
        let miss = g.send(.timer(.decisionDeadline), after: 6)
        #expect(Harness.spoken(miss).isEmpty)
        #expect(miss.contains(.schedule(.silencePrompt, afterMs: 8000)))
    }

    @Test func aiModeUsesOnlyTheShortFiller() throws {
        var (h, _) = try deciding()
        let first = h.send(.timer(.filler), after: 1.3)
        #expect(Harness.spoken(first) == ["はい。"])
        h.r.state.current?.fillerCount = 1
        let second = h.send(.timer(.filler), after: 0.5)
        #expect(Harness.spoken(second) == ["はい。"])
    }

    @Test func aStaleEarlySentenceIsIgnored() throws {
        var (h, req) = try deciding()
        let d = Decision(intent: .delivery, action: .requestOkihai, say: ["玄関前にお願いできますか？"], facts: VisitFacts())
        h.send(.brain(.decision(turn: req.turn, d)), after: 1)
        let late = h.send(.brain(.early(turn: req.turn, sentence: "玄関前にお願いできますか？")), after: 0.1)
        #expect(Harness.spoken(late).isEmpty)
    }
}
