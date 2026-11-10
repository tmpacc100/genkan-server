import Foundation
import Testing
@testable import GenkanCore
import GenkanWire

/// The butler's manners after a visit is resolved, and what faces change (owner-facing only).
@Suite struct VisitBehaviourTests {
    func started() -> Harness {
        var h = Harness()
        h.send(.person(on: true))
        h.play(h.send(.press(on: true)))
        return h
    }

    @Test func goodbyeAfterRefusalGetsOneFarewellNotARepeat() {
        var h = started()
        h.play(h.send(.speech(.final(text: "光回線のご案内で近所を回っております。", confidence: 0.95)), after: 2))
        h.play(h.send(.speech(.final(text: "株式会社ひかりネットと申します。", confidence: 0.95)), after: 2))
        #expect(h.r.state.current?.refused == true)
        let bye = h.send(.speech(.final(text: "わかりました、失礼します。", confidence: 0.95)), after: 2)
        #expect(Harness.spoken(bye) == ["ありがとうございました。失礼いたします。"])
        h.play(bye)
        let again = h.send(.speech(.final(text: "あ、すみません、もう一つだけ。", confidence: 0.95)), after: 2)
        #expect(Harness.spoken(again).isEmpty)
    }

    @Test func leavingTheFuzaihyoIsNotADoorRequest() {
        let c = RuleClassifier().classify("わかりました。不在票を入れておきます。")
        #expect(c.intent != .doorRequest)
        #expect(RuleClassifier().classify("中に入れてください").intent == .doorRequest)
    }

    @Test func decliningToLeaveAMessageIsRecordedAsSuch() {
        var h = started()
        h.play(h.send(.speech(.final(text: "ご主人はいらっしゃいますか。", confidence: 0.95)), after: 2))
        let r = h.send(.speech(.final(text: "いえ、大丈夫です。また来ます。", confidence: 0.95)), after: 2)
        #expect(Harness.spoken(r) == ["ありがとうございました。失礼いたします。"])
        h.play(r)
        h.send(.person(on: false), after: 1)
        h.send(.timer(.visitorGone), after: 4)
        #expect(h.r.state.lastEnded?.outcome == .noMessage)
    }

    @Test func householdFaceChangesTheHeadlineButNothingIsSaid() {
        var h = started()
        let fact = IdentityFact(identityId: "mother", kind: .household, displayName: "母", decision: .known, score: 0.6, frames: 3)
        let fx = h.send(.identity(fact))
        #expect(Harness.spoken(fx).isEmpty)
        #expect(h.r.state.current?.snap.headline == "家族・母")
        #expect(h.r.state.current?.snap.identityLabel == "家族・母")
    }

    @Test func returningStrangerIsLabelledWithTheLastVisit() {
        var h = started()
        let last = Date(timeIntervalSince1970: 1_762_664_400 - 86_400 * 2)  // two days earlier, 14:00 JST
        let fact = IdentityFact(identityId: "stranger-1", kind: .stranger, displayName: nil, decision: .known, score: 0.42, frames: 2,
                                lastSeen: last, priorVisits: 1)
        h.send(.identity(fact))
        #expect(h.r.state.current?.snap.headline == "以前にも来た方（11/07 昼）")
        // Once the visitor says who they are, their words win.
        h.send(.speech(.final(text: "光回線のご案内で回っております。", confidence: 0.95)), after: 2)
        #expect(h.r.state.current?.snap.headline.hasPrefix("営業") == true)
        #expect(h.r.state.current?.snap.identityLabel == "以前にも来た方（11/07 昼）")
    }

    @Test func knownCourierFaceIsHedgedUntilTheyIntroduceThemselves() {
        var h = started()
        let fact = IdentityFact(identityId: "courier-1", kind: .courier, displayName: "ヤマトの配達員A", company: "ヤマト",
                                decision: .known, score: 0.55, frames: 2, priorVisits: 2)
        h.send(.identity(fact))
        #expect(h.r.state.current?.snap.headline == "配達員らしき方・ヤマト")
        #expect(h.r.state.current?.snap.identityLabel == "ヤマトの配達員A（3回目）")
        h.send(.speech(.final(text: "ヤマト運輸です。お荷物のお届けです。", confidence: 0.95)), after: 2)
        #expect(h.r.state.current?.snap.headline == "配達員・ヤマト")
    }

    @Test func faceWordsNeverReachTheDoor() {
        // The fixed rule 「顔で分かったことは口にしない」: no template mentions identity labels.
        let all = TemplateCatalog(rules: .default).allSentences.joined()
        for w in ["以前にも", "家族・", "配達員A", "回目"] { #expect(!all.contains(w)) }
    }
}
