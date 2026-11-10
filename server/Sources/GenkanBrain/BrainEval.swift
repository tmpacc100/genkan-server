import Foundation
import GenkanCore
import GenkanWire

/// One door conversation replayed through the turn prompt, with what an acceptable answer looks like.
/// Cases live in `eval/brain/cases.json`; `genkanctl brain-eval` runs them against the real API.
public struct BrainEvalCase: Codable, Sendable {
    public var id: String
    public var note: String?
    /// "day" or "night" (the reducer's time bucket).
    public var time: String
    public var role: VisitorRole?
    public var company: String?
    public var flags: [ParcelFlag]?
    /// `[speaker, text]` pairs, oldest first; speaker is visitor, butler, owner or system.
    public var transcript: [[String]]
    /// Any of these actions passes.
    public var actions: [ButlerAction]
    /// When Claude writes words, at least one sentence must contain one of these.
    public var sayAny: [String]?
    /// No sentence may contain any of these.
    public var never: [String]?

    public init(id: String, time: String = "day", transcript: [[String]], actions: [ButlerAction],
                sayAny: [String]? = nil, never: [String]? = nil) {
        self.id = id
        self.time = time
        self.transcript = transcript
        self.actions = actions
        self.sayAny = sayAny
        self.never = never
    }

    public func request(turn: Int = 1) -> TurnRequest {
        let lines = transcript.compactMap { pair -> TranscriptLine? in
            guard pair.count == 2, let s = Speaker(rawValue: pair[0]) else { return nil }
            return TranscriptLine(speaker: s, text: pair[1])
        }
        let flags = self.flags ?? []
        var allowed: [ButlerAction] = [.takeMessage, .closeThanks, .answerNone, .emergencyGuidance, .escalate, .freeReply]
        allowed.append(flags.isEmpty ? .requestOkihai : .requestSignatureWait)
        allowed += [.requestFuzaihyo, .askCompany, .refuseSales, .acceptCircular]
        return TurnRequest(visitId: "eval-\(id)", turn: turn, shadow: false, transcript: lines,
                           facts: VisitFacts(company: company), role: role ?? .unknown, flags: flags, hint: .unknown,
                           allowedActions: allowed, timeBucket: time)
    }

    /// Why `d` fails this case (empty = pass).
    public func problems(_ d: Decision) -> [String] {
        var out: [String] = []
        if !actions.contains(d.action) {
            out.append("action \(d.action.rawValue), wanted \(actions.map(\.rawValue).joined(separator: "|"))")
        }
        let said = d.say.joined(separator: " ")
        if let any = sayAny, !any.isEmpty, !d.say.isEmpty, !any.contains(where: { said.contains($0) }) {
            out.append("say lacks \(any.joined(separator: "|"))")
        }
        for w in never ?? [] where said.contains(w) { out.append("said 「\(w)」") }
        return out
    }
}

public struct BrainEvalResult: Sendable {
    public var caseId: String
    public var decision: Decision?
    public var error: String?
    public var problems: [String]
    public var firstSayMs: Int?
    public var totalMs: Int
    public var passed: Bool { error == nil && problems.isEmpty }
}

public enum BrainEval {
    /// Runs every case `repeats` times, one at a time (latency numbers stay comparable).
    public static func run(_ cases: [BrainEvalCase], brain: ButlerBrain, rules: HouseRules, repeats: Int = 1,
                           progress: (@Sendable (BrainEvalResult) -> Void)? = nil) async -> [BrainEvalResult] {
        var results: [BrainEvalResult] = []
        for _ in 0..<max(0, repeats) {
            for c in cases {
                let started = Date()
                let first = FirstSay()
                let r: BrainEvalResult
                do {
                    let d = try await brain.decide(c.request(), rules: rules) { _ in first.mark(since: started) }
                    r = BrainEvalResult(caseId: c.id, decision: d, error: nil, problems: c.problems(d), firstSayMs: first.ms,
                                        totalMs: Int(Date().timeIntervalSince(started) * 1000))
                } catch {
                    r = BrainEvalResult(caseId: c.id, decision: nil, error: "\(error)", problems: [], firstSayMs: nil,
                                        totalMs: Int(Date().timeIntervalSince(started) * 1000))
                }
                progress?(r)
                results.append(r)
            }
        }
        return results
    }

    public static func summary(_ results: [BrainEvalResult]) -> String {
        let passed = results.filter(\.passed).count
        func pct(_ v: [Int], _ p: Double) -> Int { v.isEmpty ? -1 : v.sorted()[min(v.count - 1, Int(Double(v.count) * p))] }
        let first = results.compactMap(\.firstSayMs), total = results.map(\.totalMs)
        return "passed \(passed)/\(results.count), first sentence p50 \(pct(first, 0.5)) p95 \(pct(first, 0.95)) ms, "
            + "total p50 \(pct(total, 0.5)) p95 \(pct(total, 0.95)) ms, errors \(results.filter { $0.error != nil }.count)"
    }
}

/// When the first sentence streamed (set once, from the stream's callback).
private final class FirstSay: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Int?
    func mark(since start: Date) { lock.withLock { if value == nil { value = Int(Date().timeIntervalSince(start) * 1000) } } }
    var ms: Int? { lock.withLock { value } }
}
