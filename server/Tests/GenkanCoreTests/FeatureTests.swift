import Foundation
import Testing
@testable import GenkanCore
import GenkanWire

/// Owner features added after v1: coaching the butler and house notes.
@Suite struct CoachTests {
    func started() -> Harness {
        var h = Harness()
        h.send(.person(on: true))
        h.play(h.send(.press(on: true)))
        return h
    }

    @Test func okihaiChipAsksForOkihaiAndEndsAsOkihai() {
        var h = started()
        h.play(h.send(.speech(.final(text: "ヤマト運輸です。", confidence: 0.95)), after: 2))
        let fx = h.send(.owner(.coach(commandId: "k1", device: "iphone-1", chip: .okihai)), after: 1)
        #expect(fx.contains(.commandResult(commandId: "k1", result: .accepted)))
        #expect(Harness.spoken(fx).contains { $0.contains("置き配をお願いできますか") })
        #expect(h.r.state.current?.okihaiRequested == true)
        #expect(h.r.state.current?.snap.floorDevice == nil)
        #expect(h.r.state.current?.transcript.last?.text == "（家の者の指示：置き配で）")
    }

    @Test func redeliveryChipAsksForTheSlip() {
        var h = started()
        let fx = h.send(.owner(.coach(commandId: "k2", device: "watch-1", chip: .redelivery)), after: 2)
        #expect(Harness.spoken(fx).contains("お手数ですが、不在票を入れていただけますか。再配達は家の者が手配します。"))
        #expect(h.r.state.current?.fuzaihyoRequested == true)
    }

    @Test func refuseChipRefusesAndMessageChipAsksForOne() {
        var h = started()
        let refuse = h.send(.owner(.coach(commandId: "k3", device: "iphone-1", chip: .refuse)), after: 2)
        #expect(Harness.spoken(refuse).contains("申し訳ありませんが、当家ではご案内をお断りしております。"))
        #expect(h.r.state.current?.refused == true)

        var m = started()
        let msg = m.send(.owner(.coach(commandId: "k4", device: "iphone-1", chip: .message)), after: 2)
        #expect(Harness.spoken(msg).contains("よろしければ、お名前とご用件をお話しください。"))
        #expect(m.r.state.current?.askedMessage == true)
    }

    @Test func coachStopsPendingDecisionAndQueuedSpeech() {
        var h = started()
        h.play(h.send(.speech(.final(text: "あのう、ちょっとお聞きしたいことがあるんですが", confidence: 0.6)), after: 2))
        let fx = h.send(.owner(.coach(commandId: "k5", device: "iphone-1", chip: .message)), after: 0.5)
        #expect(fx.contains(.cancelBrain))
        #expect(fx.contains(.dropQueue(.skippable)))
        #expect(!fx.contains(.dropQueue(.bargeIn)))
        #expect(fx.contains(.cancel(.decisionDeadline)))
    }

    @Test func coachIsRefusedWhileTheOwnerHoldsTheFloorAndTheSameChipIsNotRepeated() {
        var h = started()
        h.send(.owner(.takeover(commandId: "t", device: "watch-1", force: false)), after: 1)
        let busy = h.send(.owner(.coach(commandId: "k6", device: "iphone-1", chip: .okihai)), after: 1)
        #expect(busy.contains(.commandResult(commandId: "k6", result: .floorBusy)))
        #expect(Harness.spoken(busy).isEmpty)

        var g = started()
        g.send(.owner(.coach(commandId: "a", device: "iphone-1", chip: .message)), after: 1)
        let again = g.send(.owner(.coach(commandId: "b", device: "watch-1", chip: .message)), after: 0.2)
        #expect(Harness.spoken(again).isEmpty)
    }

    @Test func coachDuringTheGreetingKeepsTheRecordingNotice() {
        var h = Harness()
        h.send(.person(on: true))
        let ring = h.send(.press(on: true))
        #expect(Harness.spoken(ring).contains("会話は録音されます。"))
        // The owner taps before the greeting has been heard: nothing of the greeting may be dropped.
        let fx = h.send(.owner(.coach(commandId: "g", device: "iphone-1", chip: .message)), after: 0.5)
        #expect(!fx.contains(.dropQueue(.bargeIn)))
        #expect(!fx.contains(.dropQueue(.all)))
        #expect(Harness.spoken(fx).contains("よろしければ、お名前とご用件をお話しください。"))
    }

    @Test func noVisitMeansNoCoach() {
        var h = Harness()
        let fx = h.send(.owner(.coach(commandId: "x", device: "iphone-1", chip: .okihai)))
        #expect(Harness.spoken(fx).isEmpty)
    }
}

@Suite struct HouseNotesTests {
    @Test func plainFactsPass() throws {
        let notes = try HouseNotes.validated([" 宅配ボックスは門の右側にあります。", "", "犬がいますが、吠えるだけです。"], householdNames: ["牧野"])
        #expect(notes == ["宅配ボックスは門の右側にあります。", "犬がいますが、吠えるだけです。"])
    }

    @Test func privateThingsAreRejected() {
        for bad in ["来週は旅行で留守です。", "牧野は夕方に戻ります。", "鍵はポストの中です。", "詳しくは https://example.com へ", "暗証番号は123456です。"] {
            #expect(throws: RulesError.self) { try HouseNotes.validated([bad], householdNames: ["牧野"]) }
        }
        #expect(throws: RulesError.self) { try HouseNotes.validated(Array(repeating: "x", count: 1) + (0..<11).map { "メモ\($0)" }, householdNames: []) }
    }
}
