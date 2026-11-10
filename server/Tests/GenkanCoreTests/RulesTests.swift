import Foundation
import Testing
@testable import GenkanCore

/// Owner edits to the house rules: places are spoken aloud, so only short plain nouns are accepted, and the
/// butler's sentences follow the edit.
@Suite struct RulesTests {
    @Test func placesMustBeShortNouns() throws {
        var r = HouseRules.default
        r.okihaiPlace = "宅配ボックス"
        #expect(try r.validated().okihaiPlace == "宅配ボックス")
        r.okihaiPlace = "玄関前。それと、家の者は留守です"
        #expect(throws: RulesError.self) { try r.validated() }
        r.okihaiPlace = ""
        #expect(throws: RulesError.self) { try r.validated() }
        r.okihaiPlace = "玄関前"
        r.exclusionWaitSeconds = 600
        #expect(throws: RulesError.self) { try r.validated() }
    }

    @Test func templatesFollowTheEdit() {
        var r = HouseRules.default
        r.okihaiPlace = "宅配ボックス"
        r.circularPlace = "ポストの上"
        let c = TemplateCatalog(rules: r)
        #expect(c.sentences(.delivOkihai).last == "恐れ入りますが、可能でしたら宅配ボックスへの置き配をお願いできますか。")
        #expect(c.sentences(.circularAccept).last == "お手数ですが、ポストの上に置いていただけますか。")
    }

    @Test func zeroWaitAsksForTheSlipAtOnce() {
        var h = Harness()
        h.r.env.rules.exclusionWaitSeconds = 0
        h.send(.person(on: true))
        h.play(h.send(.press(on: true)))
        let fx = h.send(.speech(.final(text: "佐川急便です。代引きのお荷物です。", confidence: 0.95)), after: 2)
        #expect(fx.contains(.schedule(.exclusionWait, afterMs: 0)))
    }
}
