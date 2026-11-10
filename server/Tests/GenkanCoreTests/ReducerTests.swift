import Foundation
import Testing
@testable import GenkanCore
import GenkanWire

/// Drives the pure reducer with stamped inputs on a fake timeline.
struct Harness {
    var r = VisitReducer(state: HouseState(simulated: true))
    var t = Date(timeIntervalSince1970: 1_762_664_400) // 2025-11-09 14:00 JST
    var mono: UInt64 = 1_000_000_000
    var log: [VisitEffect] = []

    @discardableResult
    mutating func send(_ i: VisitInput, after seconds: Double = 0.1) -> [VisitEffect] {
        t = t.addingTimeInterval(seconds)
        mono += UInt64(seconds * 1e9)
        let fx = r.reduce(Stamped(i, wall: t, mono: mono))
        log += fx
        return fx
    }

    /// Finish every sentence spoken by the given effects, in order.
    mutating func play(_ fx: [VisitEffect]) {
        for case .speak(let ss) in fx {
            for s in ss {
                send(.talk(.sentenceStarted(s.id)))
                send(.talk(.sentenceFinished(s.id)), after: 1.5)
            }
        }
    }

    static func spoken(_ fx: [VisitEffect]) -> [String] {
        fx.flatMap { e -> [String] in if case .speak(let ss) = e { return ss.map(\.text) }; return [] }
    }
}

@Suite struct ReducerTests {
    @Test func courierTakeoverAcceptanceFlow() throws {
        var h = Harness()
        h.send(.person(on: true))
        let press = h.send(.press(on: true))
        #expect(press.contains(.openTalk))
        let greeting = Harness.spoken(press)
        #expect(greeting.first == "こんにちは。自動応答のアシスタントです。")
        #expect(greeting.last == "ご用件をお伺いします。")
        #expect(press.contains { if case .liveActivity(let u) = $0 { return u.kind == .start && u.alert }; return false })
        h.play(press)

        let reply = h.send(.speech(.final(text: "ヤマト運輸です。お荷物のお届けに参りました。", confidence: 0.98)), after: 2)
        #expect(Harness.spoken(reply) == ["お届けありがとうございます。", "恐れ入りますが、可能でしたら玄関前への置き配をお願いできますか。"])
        #expect(h.r.state.current?.snap.headline == "配達員・ヤマト")
        // First sentence plays; the owner takes over during the second one.
        var ids: [String] = []
        for case .speak(let ss) in reply { ids += ss.map(\.id) }
        h.send(.talk(.sentenceStarted(ids[0])))
        h.send(.talk(.sentenceFinished(ids[0])), after: 1.6)
        h.send(.talk(.sentenceStarted(ids[1])))
        let take = h.send(.owner(.takeover(commandId: "c1", device: "watch-1", force: false)), after: 1.2)
        #expect(take.contains(.dropQueue(.all)))
        #expect(take.contains(.resetTalk(reopen: true)))
        #expect(take.contains(.commandResult(commandId: "c1", result: .granted)))
        #expect(take.contains(.floor(visitId: h.r.state.current!.snap.id, device: "watch-1")))
        h.send(.talk(.cut(sentenceId: ids[1], heardChars: 12)))
        let ready = h.send(.talk(.ready), after: 0.15)
        #expect(Harness.spoken(ready) == ["♪"])
        let rendered = h.send(.owner(.rendered(commandId: "c1", device: "watch-1")), after: 0.3)
        #expect(rendered.contains(.schedule(.bridge, afterMs: 2500)))
        let ptt = h.send(.owner(.pttStart(device: "watch-1")), after: 0.5)
        #expect(ptt.contains(.cancel(.bridge)))
        // A late bridge timer must not speak once the owner talks.
        #expect(Harness.spoken(h.send(.timer(.bridge), after: 0.7)).isEmpty)
        h.send(.speech(.ownerFinal(text: "玄関の前に置いてください。")), after: 2)
        h.send(.speech(.final(text: "はい、置いておきますね。", confidence: 0.97)), after: 3)
        let back = h.send(.owner(.handback(commandId: "c2", device: "watch-1")), after: 2)
        #expect(Harness.spoken(back) == ["ありがとうございます。どうぞお気をつけて。"])
        h.play(back)
        h.send(.person(on: false), after: 1)
        let end = h.send(.timer(.visitorGone), after: 3)
        let ended = try #require(end.compactMap { e -> VisitSnapshot? in if case .visitEnded(let s) = e { return s }; return nil }.first)
        #expect(ended.outcome == .okihai)
        #expect(ended.quietLine == "配達員・ヤマト — 置き配で対応済み（途中からあなた）")
        #expect(h.r.state.current == nil)
        #expect(end.contains(.closeTalk(drain: true)))
    }

    @Test func courierWithoutTakeoverEndsWithQuietLine() throws {
        var h = Harness()
        h.send(.person(on: true))
        h.play(h.send(.press(on: true)))
        h.play(h.send(.speech(.final(text: "佐川急便です。お荷物です。", confidence: 0.95))))
        h.play(h.send(.speech(.final(text: "はい、玄関前に置いておきますね。", confidence: 0.95))))
        h.send(.person(on: false))
        let end = h.send(.timer(.visitorGone), after: 3)
        let s = try #require(end.compactMap { e -> VisitSnapshot? in if case .visitEnded(let s) = e { return s }; return nil }.first)
        #expect(s.quietLine == "配達員・佐川 — 置き配で対応済み")
    }

    @Test func codParcelEscalatesThenAsksForFuzaihyo() throws {
        var h = Harness()
        h.play(h.send(.press(on: true)))
        let fx = h.send(.speech(.final(text: "ヤマト運輸です。代引きで3,280円になります。", confidence: 0.95)))
        #expect(Harness.spoken(fx).first == "申し訳ありません、自動応答のためお支払いができません。")
        #expect(h.r.state.current?.snap.phase == .needsOwner)
        #expect(h.r.state.current?.snap.line == "代引き 3,280円")
        #expect(fx.contains { if case .notify(let n) = $0 { return n.level == .timeSensitive }; return false })
        let wait = h.send(.timer(.exclusionWait), after: 20)
        #expect(Harness.spoken(wait) == ["お待たせしました。お手数ですが、不在票を入れていただけますか。"])
    }

    @Test func salesIsAskedThenRefused() {
        var h = Harness()
        h.play(h.send(.press(on: true)))
        let ask = h.send(.speech(.final(text: "光回線のご案内で近所を回っております。", confidence: 0.95)))
        #expect(Harness.spoken(ask) == ["恐れ入りますが、会社名とご用件をお聞かせいただけますか。"])
        h.play(ask)
        let refuse = h.send(.speech(.final(text: "〇〇テレコムと申します。お得なプランのご紹介です。", confidence: 0.95)))
        #expect(Harness.spoken(refuse).contains("今後のご訪問もご遠慮いただけますと幸いです。"))
        #expect(h.r.state.current?.snap.role == .sales)
    }

    @Test func emergencyIsHandledInEveryStateWithoutFuzaihyo() {
        var h = Harness()
        h.play(h.send(.press(on: true)))
        let fx = h.send(.speech(.final(text: "火事です！助けてください！", confidence: 0.9)))
        #expect(Harness.spoken(fx).contains("緊急の場合は119番か110番に通報してください。"))
        #expect(fx.contains(.announce("玄関で緊急の知らせがあります。確認してください。")))
        let follow = h.send(.speech(.final(text: "中に誰かいますか？", confidence: 0.9)))
        #expect(Harness.spoken(follow) == ["申し訳ありません、私には分かりません。", "家の者に今知らせています。"])
        #expect(Harness.spoken(h.send(.timer(.exclusionWait), after: 20)).isEmpty)
    }

    @Test func occupancyProbesAreGuardedAndEscalateOnRepeat() {
        var h = Harness()
        h.play(h.send(.press(on: true)))
        let first = h.send(.speech(.final(text: "ご主人はいらっしゃいますか？", confidence: 0.9)))
        #expect(Harness.spoken(first).first == "申し訳ありませんが、ご在宅かどうかはお答えできません。")
        h.play(first)
        let second = h.send(.speech(.final(text: "何時に帰ってきますか？", confidence: 0.9)))
        #expect(Harness.spoken(second).first == "申し訳ありませんが、そのご質問にはお答えできません。")
        #expect(h.r.state.current?.snap.phase == .needsOwner)
    }

    @Test func uncertainTurnGoesToClaudeWithFillerAndDeadline() {
        var h = Harness()
        h.play(h.send(.press(on: true)))
        let fx = h.send(.speech(.final(text: "あの、ちょっとお尋ねしたいのですが。", confidence: 0.9)))
        #expect(fx.contains { if case .requestTurn(let r) = $0 { return !r.shadow }; return false })
        #expect(fx.contains(.schedule(.decisionDeadline, afterMs: ReducerEnv().decisionDeadlineMs)))
        #expect(fx.contains(.schedule(.filler, afterMs: ReducerEnv().fillerMs)))
        // Claude answers in time with a free reply.
        let turn = h.r.state.current!.snap.turns
        let d = Decision(intent: .unknown, action: .takeMessage, say: ["はい、どのようなご用件でしょうか。"], facts: VisitFacts())
        let reply = h.send(.brain(.decision(turn: turn, d)), after: 1.2)
        #expect(Harness.spoken(reply) == ["はい、どのようなご用件でしょうか。"])
        // A stale decision for an older turn is ignored.
        #expect(Harness.spoken(h.send(.brain(.decision(turn: turn - 1, d)))).isEmpty)
    }

    @Test func claudeMissFallsBackToMessageTaking() {
        var h = Harness()
        h.play(h.send(.press(on: true)))
        h.send(.speech(.final(text: "えーと、あのですね。", confidence: 0.9)))
        let fx = h.send(.timer(.decisionDeadline), after: 2.5)
        #expect(Harness.spoken(fx).first == "よろしければ、お名前とご用件をお話しください。")
    }

    @Test func takeoverRespectsTheFloor() {
        var h = Harness()
        h.send(.press(on: true))
        #expect(h.send(.owner(.takeover(commandId: "a", device: "iphone-1", force: false))).contains(.commandResult(commandId: "a", result: .granted)))
        #expect(h.send(.owner(.takeover(commandId: "b", device: "watch-1", force: false))).contains(.commandResult(commandId: "b", result: .floorBusy)))
        #expect(h.send(.owner(.takeover(commandId: "c", device: "iphone-1", force: false))).contains(.commandResult(commandId: "c", result: .alreadyOwner)))
        #expect(h.send(.owner(.takeover(commandId: "d", device: "watch-1", force: true))).contains(.commandResult(commandId: "d", result: .granted)))
    }

    @Test func bridgeSpeaksWhenOwnerStaysSilent() {
        var h = Harness()
        h.send(.press(on: true))
        h.send(.owner(.takeover(commandId: "a", device: "watch-1", force: false)))
        h.send(.talk(.ready))
        h.send(.owner(.rendered(commandId: "a", device: "watch-1")))
        #expect(Harness.spoken(h.send(.timer(.bridge), after: 2.5)) == ["失礼いたします。ここからは家の者がお話しします。"])
    }

    /// Recorded 2026-11-09: two 「玄関前に置いて」 taps 1.2 s apart were both read out back to back, and the
    /// echo of the second one was transcribed as the visitor saying 「ダサイとのことです。。」.
    @Test func repeatedRelayTapIsSpokenOnce() {
        var h = Harness()
        h.play(h.send(.press(on: true)))
        let first = h.send(.owner(.quick(commandId: "q1", device: "iphone-1", phrase: .leaveAtDoor)))
        #expect(Harness.spoken(first) == ["家の者から、『玄関前に置いてください』とのことです。"])
        let second = h.send(.owner(.quick(commandId: "q2", device: "iphone-1", phrase: .leaveAtDoor)), after: 1.2)
        #expect(Harness.spoken(second).isEmpty)
        #expect(second.contains(.commandResult(commandId: "q2", result: .accepted)))
        // Once the first has been heard, asking again is a deliberate repeat and is spoken.
        h.play(first)
        let again = h.send(.owner(.quick(commandId: "q3", device: "iphone-1", phrase: .leaveAtDoor)), after: 3)
        #expect(Harness.spoken(again) == ["家の者から、『玄関前に置いてください』とのことです。"])
        // Same for 「すぐ参ります」.
        let door1 = h.send(.owner(.atDoor(commandId: "d1", device: "iphone-1")), after: 5)
        let door2 = h.send(.owner(.atDoor(commandId: "d2", device: "iphone-1")), after: 1.1)
        #expect(Harness.spoken(door1) == ["家の者から、『すぐ参ります』とのことです。"])
        #expect(Harness.spoken(door2).isEmpty)
        #expect(door2.contains(.commandResult(commandId: "d2", result: .accepted)))
    }

    @Test func comingNowStopsTheButler() throws {
        var h = Harness()
        h.play(h.send(.press(on: true)))
        let fx = h.send(.owner(.atDoor(commandId: "x", device: "iphone-1")))
        #expect(Harness.spoken(fx) == ["家の者から、『すぐ参ります』とのことです。"])
        #expect(fx.contains(.closeTalk(drain: true)))
        h.send(.speech(.final(text: "いくらですか？", confidence: 0.9)))
        #expect(!h.log.contains { if case .requestTurn = $0 { return true }; return false })
        h.send(.person(on: false))
        let end = h.send(.timer(.visitorGone), after: 5)
        let s = try #require(end.compactMap { e -> VisitSnapshot? in if case .visitEnded(let s) = e { return s }; return nil }.first)
        #expect(s.outcome == .ownerHandled)
        #expect(s.quietLine == "来客 — あなたが対応")
    }

    @Test func silentVisitorGetsLadderThenClose() {
        var h = Harness()
        h.play(h.send(.press(on: true)))
        let p = h.send(.timer(.silencePrompt), after: 8)
        #expect(Harness.spoken(p) == ["ご用件がございましたら、お話しください。"])
        h.play(p)
        #expect(Harness.spoken(h.send(.timer(.silenceClose), after: 10)) == ["失礼いたします。"])
    }
}

@Suite struct ClassifierTests {
    let c = RuleClassifier()

    @Test func carriersAndExclusions() {
        #expect(c.classify("ヤマト運輸です。お荷物のお届けに参りました。").company == "ヤマト")
        #expect(c.classify("クロネコヤマトです").intent == .delivery)
        #expect(c.classify("郵便局です。書留のお届けです。").intent == .postalRegistered)
        #expect(c.classify("佐川急便です。着払いでお願いします。").flags.contains(.payment))
        #expect(c.classify("クール便のお届けです。").flags.contains(.cool))
        #expect(c.classify("代引きで3,280円です").amountYen == 3280)
    }

    @Test func safetyAndPolice() {
        #expect(c.classify("助けてください！").intent == .emergency)
        #expect(c.classify("警察です。巡回連絡で伺いました。").intent == .police)
        #expect(c.classify("昔、近所で火事があったんですよ").intent != .emergency)
    }

    @Test func salesNeedsACommercialCue() {
        #expect(c.classify("光回線のご案内です").intent == .sales)
        #expect(c.classify("町内会のお知らせです").intent == .neighbor)
        #expect(c.classify("回覧板です。お願いします。").intent == .neighborCircular)
        #expect(c.classify("ガスの点検のご連絡です").intent == .utility)
    }

    @Test func wholeWordMatching() {
        #expect(c.classify("鍵を開けてください").intent == .doorRequest)
        #expect(c.classify("鍵盤ハーモニカの集金です").intent != .doorRequest)
    }

    @Test func okihaiAcceptance() {
        #expect(c.isOkihaiAcceptance("はい、玄関前に置いておきますね。"))
        #expect(!c.isOkihaiAcceptance("置き配のご指定がないので、置き配はできないんです"))
        #expect(c.isOkihaiRequest("玄関の前に置いてください。"))
    }
}
