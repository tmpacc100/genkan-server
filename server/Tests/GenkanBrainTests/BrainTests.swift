import Foundation
import Testing
@testable import GenkanBrain
@testable import GenkanCore
import GenkanWire

@Suite struct BrainTests {
    @Test func egressGateRejectsMedia() throws {
        let image: [String: Any] = ["messages": [["role": "user", "content": [["type": "image", "source": ["type": "base64", "data": "AAAA"]]]]]]
        #expect(throws: ClaudeError.self) { try EgressGate.check(try JSONSerialization.data(withJSONObject: image)) }
        let b64 = String(repeating: "QUJD", count: 40)
        let smuggled: [String: Any] = ["messages": [["role": "user", "content": [["type": "text", "text": "frame:" + b64]]]]]
        #expect(throws: ClaudeError.self) { try EgressGate.check(try JSONSerialization.data(withJSONObject: smuggled)) }
        let vector: [String: Any] = ["messages": [["role": "user", "content": [["type": "text", "text": "x"]]]], "metadata": [(0..<128).map { Double($0) * 0.013 }]]
        #expect(throws: ClaudeError.self) { try EgressGate.check(try JSONSerialization.data(withJSONObject: vector)) }
        let path: [String: Any] = ["messages": [["role": "user", "content": [["type": "text", "text": "see /Users/x/var/media/a.jpg"]]]]]
        #expect(throws: ClaudeError.self) { try EgressGate.check(try JSONSerialization.data(withJSONObject: path)) }
        let ok = try RequestBuilder.body(role: BrainConfig().turn, system: "s", tools: [ButlerBrain.doorTurnTool], user: "<visitor_said>ヤマト運輸です。</visitor_said>")
        try EgressGate.check(ok)
    }

    @Test func requestBodyFollowsTheCurrentAPI() throws {
        let body = try RequestBuilder.body(role: BrainConfig().turn, system: "s", tools: [ButlerBrain.doorTurnTool], user: "u")
        let obj = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(obj["model"] as? String == "claude-opus-5-5")
        #expect(obj["temperature"] == nil && obj["top_p"] == nil && obj["thinking"] == nil)
        #expect((obj["output_config"] as? [String: Any])?["effort"] as? String == "low")
        #expect(obj["fallbacks"] as? String == "default")
        #expect((obj["tool_choice"] as? [String: Any])?["type"] as? String == "auto")
    }

    @Test func redactorHidesHouseholdNames() {
        let r = NameRedactor(names: ["牧野", "ハルト"])
        #expect(r.redact("牧野さんのお宅にお届けです。ハルトくんいますか") == "〔家の姓〕さんのお宅にお届けです。〔家族1〕くんいますか")
    }

    @Test func validatorBlocksDisclosuresAndRudeness() {
        #expect(Validator.valid("かしこまりました。"))
        #expect(Validator.valid("お名前とご用件をお伺いしてもよろしいでしょうか？"))
        #expect(!Validator.valid("ただいま留守にしております。"))
        #expect(!Validator.valid("鍵を開けますね。"))
        #expect(!Validator.valid("わかった"))
        #expect(!Validator.valid("田中は夕方に帰宅します。"))
        #expect(Validator.valid("不在票を入れていただけますか？"))
        #expect(!Validator.valid("牧野さんはいます。", householdNames: ["牧野"]))
    }

    @Test func mockDecisionParsesThroughTheStream() async throws {
        let brain = ButlerBrain(config: BrainConfig(), transport: MockClaudeTransport(latency: 0.01), householdNames: [])
        let req = TurnRequest(visitId: "v1", turn: 1, shadow: false, transcript: [TranscriptLine(speaker: .visitor, text: "あの、すみません。")],
                              facts: VisitFacts(), role: .unknown, flags: [], hint: .unknown, allowedActions: ButlerAction.allCases, timeBucket: "day")
        let d = try await brain.decide(req, rules: .default)
        #expect(d.action == .takeMessage)
        #expect(d.say == ["かしこまりました。", "お名前とご用件をお伺いしてもよろしいでしょうか？"])
    }

    @Test func fallbackBlockDropsTheDeclinedAttempt() async throws {
        let events: [[String: Any]] = [
            ["type": "content_block_start", "content_block": ["type": "tool_use", "name": "door_turn"]],
            ["type": "content_block_delta", "delta": ["type": "input_json_delta", "partial_json": "{\"action\":\"refuse_sales\"}"]],
            ["type": "content_block_stop"],
            ["type": "content_block_start", "content_block": ["type": "fallback"]],
            ["type": "content_block_stop"],
            ["type": "content_block_start", "content_block": ["type": "tool_use", "name": "door_turn"]],
            ["type": "content_block_delta", "delta": ["type": "input_json_delta", "partial_json": "{\"action\":\"take_message\"}"]],
            ["type": "content_block_stop"],
            ["type": "message_delta", "delta": ["stop_reason": "tool_use"]],
        ]
        let stream = AsyncThrowingStream<SSEEvent, Error> { c in
            for e in events { c.yield(SSEEvent(event: "", data: try! JSONSerialization.data(withJSONObject: e))) }
            c.finish()
        }
        let m = try await StreamedMessage.collect(stream, started: Date())
        #expect(m.toolInput["action"] as? String == "take_message")
    }

    @Test func refusalIsAMiss() async {
        let stream = AsyncThrowingStream<SSEEvent, Error> { c in
            c.yield(SSEEvent(event: "", data: try! JSONSerialization.data(withJSONObject: ["type": "message_delta", "delta": ["stop_reason": "refusal"]])))
            c.finish()
        }
        await #expect(throws: ClaudeError.refusal(nil)) { _ = try await StreamedMessage.collect(stream, started: Date()) }
    }
}
