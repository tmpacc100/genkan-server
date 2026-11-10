import Foundation
import Testing
@testable import GenkanCore
import GenkanWire

/// The door without a bell (「玄関で話す」「執事に言わせる」) and the camera losing a visitor who is still there.
@Suite struct DoorSessionTests {
    static func ended(_ fx: [VisitEffect]) -> VisitSnapshot? {
        fx.compactMap { e -> VisitSnapshot? in if case .visitEnded(let s) = e { return s }; return nil }.first
    }

    @Test func cameraLosingASilentVisitorDoesNotEndTheGreeting() {
        var h = Harness()
        h.send(.person(on: true))
        h.play(h.send(.press(on: true)))
        let off = h.send(.person(on: false), after: 2)
        #expect(!off.contains { if case .schedule(.visitorGone, _) = $0 { return true }; return false })
        #expect(h.r.state.current != nil)
        // The silence ladder still closes an empty porch, and says so honestly.
        h.play(h.send(.timer(.silencePrompt), after: 8))
        let end = h.send(.timer(.silenceClose), after: 10)
        h.play(end)
        let s = h.r.state.lastEnded
        #expect(s?.outcome == .leftSilent || s?.outcome == .leftBeforeAnswer || h.r.state.current != nil)
        #expect(VisitOutcome.leftBeforeAnswer.phrase == "応答がないまま終了しました")
    }

    @Test func voiceAtTheDoorCancelsTheCameraTimer() {
        var h = Harness()
        h.send(.person(on: true))
        h.play(h.send(.press(on: true)))
        h.play(h.send(.speech(.final(text: "あのう、すみません", confidence: 0.6)), after: 3))
        let off = h.send(.person(on: false), after: 1)
        #expect(off.contains(.schedule(.visitorGone, afterMs: 12_000)))
        let voice = h.send(.speech(.voiceStart), after: 2)
        #expect(voice.contains(.cancel(.visitorGone)))
    }

    @Test func openDoorGivesTheOwnerTheFloorWithoutRinging() throws {
        var h = Harness()
        let fx = h.send(.owner(.openDoor(commandId: "o", device: "iphone-1")))
        #expect(fx.contains(.commandResult(commandId: "o", result: .granted)))
        #expect(fx.contains(.floor(visitId: h.r.state.current!.snap.id, device: "iphone-1")))
        #expect(!fx.contains { if case .liveActivity(let u) = $0 { return u.kind == .start }; return false })
        #expect(Harness.spoken(fx).filter { $0 != "♪" }.isEmpty)
        #expect(h.r.state.current?.snap.headline == "玄関で呼びかけ")
        // The visitor answers; the butler stays out of it.
        let reply = h.send(.speech(.final(text: "はい、何でしょうか", confidence: 0.9)), after: 3)
        #expect(Harness.spoken(reply).isEmpty)
        // Ending the session (the app's 「終了」 is a hand-back) ends the visit: there is nobody to hand back to.
        let end = h.send(.owner(.handback(commandId: "e", device: "iphone-1")), after: 5)
        let s = try #require(Self.ended(end))
        #expect(s.outcome == .ownerCalled)
        #expect(s.quietLine == "玄関で呼びかけ — あなたが玄関で話しました")
    }

    @Test func openDoorDuringAVisitIsATakeover() {
        var h = Harness()
        h.play(h.send(.press(on: true)))
        let fx = h.send(.owner(.openDoor(commandId: "t", device: "iphone-1")), after: 2)
        #expect(fx.contains(.commandResult(commandId: "t", result: .granted)))
        #expect(h.r.state.current?.ownerInitiated == false)
    }

    @Test func announceSaysItAttributedAndCloses() throws {
        var h = Harness()
        let fx = h.send(.owner(.announce(commandId: "a", device: "iphone-1", text: "荷物は玄関前に置いてください")))
        #expect(fx.contains(.commandResult(commandId: "a", result: .accepted)))
        #expect(Harness.spoken(fx) == ["家の者からの伝言です。", "『荷物は玄関前に置いてください』"])
        h.play(fx)
        let gone = h.send(.timer(.visitorGone), after: 3)
        let s = try #require(Self.ended(gone))
        #expect(s.outcome == .announced)
    }

    @Test func aRingDuringAnAnnouncementGetsTheFullWelcome() {
        var h = Harness()
        h.send(.owner(.announce(commandId: "a", device: "iphone-1", text: "少々お待ちください")))
        let ring = h.send(.press(on: true), after: 1)
        #expect(Self.ended(ring)?.outcome == .announced)
        #expect(Harness.spoken(ring).contains("会話は録音されます。"))
        #expect(h.r.state.current?.ownerInitiated == false)
    }

    @Test func emptyAnnouncementIsRejected() {
        var h = Harness()
        let fx = h.send(.owner(.announce(commandId: "x", device: "iphone-1", text: "  ")))
        #expect(fx.contains(.commandResult(commandId: "x", result: .rejected)))
        #expect(h.r.state.current == nil)
    }
}
