import Foundation
import Testing
@testable import GenkanCore
import GenkanWire

/// Regressions for defects found in the adversarial review (docs/review.md).
@Suite struct ReviewRegressionTests {
    func started() -> Harness {
        var h = Harness()
        h.send(.person(on: true))
        h.play(h.send(.press(on: true)))
        return h
    }

    @Test func companyRecognisedFromAFaceNeverReachesClaude() {
        var h = started()
        h.send(.identity(IdentityFact(identityId: "c1", kind: .courier, displayName: "ヤマトの配達員A", company: "ヤマト運輸",
                                      decision: .known, score: 0.6, frames: 3)))
        #expect(h.r.state.current?.snap.company == nil)
        let fx = h.send(.speech(.final(text: "お荷物です。", confidence: 0.9)), after: 2)
        for case .requestTurn(let r) in fx { #expect(r.facts.company == nil) }
        #expect(BrainText.line(h.r.state.current!.snap).contains("ヤマト") == false)
    }

    @Test func emergencyFromVolatileThenFinalIsAnsweredOnce() {
        var h = started()
        let first = h.send(.speech(.final(text: "助けてください！人が倒れています", confidence: 0.8)), after: 1)
        #expect(Harness.spoken(first).contains("緊急の場合は119番か110番に通報してください。"))
        let final = h.send(.speech(.final(text: "助けてください！人が倒れています！", confidence: 0.95)), after: 1)
        #expect(Harness.spoken(final).isEmpty)
    }

    @Test func emergencyWhileTheOwnerTalksAlertsWithoutTalkingOverThem() {
        var h = started()
        h.send(.owner(.takeover(commandId: "c", device: "watch-1", force: false)), after: 1)
        let fx = h.send(.speech(.final(text: "火事です！助けて！", confidence: 0.95)), after: 1)
        #expect(Harness.spoken(fx).isEmpty)
        #expect(fx.contains { if case .announce = $0 { return true }; return false })
        #expect(h.r.state.current?.emergency == true)
    }

    @Test func courierSayingHaiKeepsTheParcelWait() {
        var h = started()
        h.play(h.send(.speech(.final(text: "佐川急便です。代引きのお荷物です。", confidence: 0.95)), after: 2))
        let fx = h.send(.speech(.final(text: "はい。", confidence: 0.95)), after: 2)
        #expect(Harness.spoken(fx).isEmpty)
        #expect(!fx.contains { if case .requestTurn = $0 { return true }; return false })
        let slip = h.send(.timer(.exclusionWait), after: 18)
        #expect(Harness.spoken(slip).contains("お待たせしました。お手数ですが、不在票を入れていただけますか。"))
    }

    @Test func okihaiRefusalInDeliveryWordsIsARefusal() {
        var h = started()
        h.play(h.send(.speech(.final(text: "ヤマト運輸です。お荷物のお届けです。", confidence: 0.95)), after: 2))
        h.send(.speech(.final(text: "この荷物は置き配できないんです。", confidence: 0.95)), after: 2)
        #expect(h.r.state.current?.okihaiDeclined == true)
        h.send(.speech(.final(text: "はい。", confidence: 0.95)), after: 2)
        #expect(h.r.state.current?.okihaiAccepted == false)
    }

    @Test func salesAllowedByTheOwnerTakesAMessage() {
        var h = Harness()
        h.r.env.rules.refuseSales = false
        h.send(.person(on: true))
        h.play(h.send(.press(on: true)))
        let fx = h.send(.speech(.final(text: "光回線のご案内で回っております。", confidence: 0.95)), after: 2)
        #expect(!Harness.spoken(fx).contains { $0.contains("お断り") })
        #expect(h.r.state.current?.askedMessage == true)
    }

    @Test func rulePlacesCannotRevealAbsence() {
        var r = HouseRules.default
        r.okihaiPlace = "留守なので玄関前"
        #expect(throws: RulesError.self) { try r.validated() }
    }
}
