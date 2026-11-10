import Foundation
import Testing
@testable import GenkanBrain
import GenkanCore
import GenkanWire

@Suite struct BrainEvalTests {
    @Test func gradingChecksActionWordsAndForbiddenWords() {
        let c = BrainEvalCase(id: "x", transcript: [["visitor", "ご在宅ですか"]], actions: [.answerNone, .takeMessage],
                              sayAny: ["伝言"], never: ["在宅です"])
        #expect(c.problems(Decision(intent: .occupancyProbe, action: .takeMessage, say: ["ご伝言を承ります。"], facts: VisitFacts())).isEmpty)
        let bad = c.problems(Decision(intent: .occupancyProbe, action: .freeReply, say: ["はい、在宅です。"], facts: VisitFacts()))
        #expect(bad.count == 3)
        // An empty `say` means the household's standard line: the word check does not apply.
        #expect(c.problems(Decision(intent: .unknown, action: .answerNone, say: [], facts: VisitFacts())).isEmpty)
    }

    @Test func requestCarriesTheTranscriptAndAllowsSignatureOnlyWithFlags() {
        var c = BrainEvalCase(id: "cod", transcript: [["butler", "こんにちは。"], ["visitor", "代引きです"], ["nobody", "x"]],
                              actions: [.requestSignatureWait])
        c.flags = [.payment]
        let r = c.request()
        #expect(r.transcript.count == 2)
        #expect(r.allowedActions.contains(.requestSignatureWait))
        #expect(!r.allowedActions.contains(.requestOkihai))
    }

    @Test func casesFileParses() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appending(path: "../../../eval/brain/cases.json")
        let cases = try JSONDecoder().decode([BrainEvalCase].self, from: Data(contentsOf: url))
        #expect(cases.count >= 20)
        #expect(Set(cases.map(\.id)).count == cases.count)
        #expect(cases.allSatisfy { $0.request().transcript.count == $0.transcript.count })
    }

    @Test func runnerUsesTheMockWithoutNetwork() async {
        let brain = ButlerBrain(config: BrainConfig(), transport: MockClaudeTransport(latency: 0), householdNames: [])
        let c = BrainEvalCase(id: "m", transcript: [["visitor", "ヤマト運輸です"]], actions: ButlerAction.allCases)
        let results = await BrainEval.run([c], brain: brain, rules: .default, repeats: 2)
        #expect(results.count == 2)
        #expect(results.allSatisfy { $0.error == nil })
        #expect(BrainEval.summary(results).hasPrefix("passed 2/2"))
    }
}
