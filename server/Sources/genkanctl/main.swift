import Foundation
import GenkanBrain
import GenkanCore
import GenkanMemory
import GenkanNotify
import GenkanSpeech
import GenkanWire

// genkanctl: operator CLI for the Genkan home server.
//   genkanctl status | ring <scenario> | ask "<plain words>" [--offline] | visits | transcribe <file.s16>
let args = Array(CommandLine.arguments.dropFirst())
let base = ProcessInfo.processInfo.environment["GENKAN_URL"] ?? "http://127.0.0.1:7443"
let token = ProcessInfo.processInfo.environment["GENKAN_TOKEN"]

func request(_ method: String, _ path: String, _ body: Data? = nil) async throws -> Data {
    var r = URLRequest(url: URL(string: base + path)!)
    r.httpMethod = method
    r.httpBody = body
    r.setValue("application/json", forHTTPHeaderField: "Content-Type")
    if let token { r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
    r.timeoutInterval = 60
    let (data, resp) = try await URLSession.shared.data(for: r)
    if let http = resp as? HTTPURLResponse, http.statusCode >= 300 {
        throw NSError(domain: "genkanctl", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: String(decoding: data, as: UTF8.self)])
    }
    return data
}

func usage() -> Never {
    print("""
    usage: genkanctl status
           genkanctl ring <scenario>
           genkanctl ask "<plain words>" [--offline]
           genkanctl visits
           genkanctl seed
           genkanctl transcribe <16 kHz s16le file>
           genkanctl push-check <secrets dir>    (APNs key, topic and broadcast channels; sends no notification)
           genkanctl wifi <var dir> [days]       (doorbell Wi-Fi signal per hour and outages; reads the database)
           genkanctl brain-eval <cases.json> [--model m] [--effort e] [--thinking disabled] [--repeat n] [--templates] [--list]
                                                 (replays door conversations through Claude; billed API calls)
           genkanctl latency <var dir> [days]    (latency hops and Claude timings, p50/p95; reads the database)
    """)
    exit(2)
}

guard let command = args.first else { usage() }
do {
    switch command {
    case "status":
        print(String(decoding: try await request("GET", "/v1/status"), as: UTF8.self))
    case "ring":
        guard args.count > 1 else { usage() }
        print(String(decoding: try await request("POST", "/test/ring", try JSONEncoder().encode(["scenario": args[1]])), as: UTF8.self))
    case "seed":
        print(String(decoding: try await request("POST", "/test/seed", Data("{}".utf8)), as: UTF8.self))
    case "ask":
        guard args.count > 1 else { usage() }
        let body = try WireJSON.encoder().encode(SearchRequest(q: args[1], offline: args.contains("--offline")))
        let r = try WireJSON.decoder().decode(SearchResponse.self, from: try await request("POST", "/v1/search", body))
        print(r.answer ?? "（回答なし）")
        for c in r.cards { print("  \(c.visitId)  \(c.quietLine)") }
        print("  [\(r.source.rawValue)\(r.window.map { ", \($0)" } ?? "")]")
    case "visits":
        let vs = try WireJSON.decoder().decode([VisitDTO].self, from: try await request("GET", "/v1/visits?limit=20"))
        let f = DateFormatter()
        f.dateFormat = "MM/dd HH:mm"
        f.timeZone = TimeZone(identifier: "Asia/Tokyo")
        for v in vs { print("\(f.string(from: v.pressedAt ?? Date()))  \(v.quietLine)  [\(v.id)]") }
    case "wifi":
        guard args.count > 1 else { usage() }
        let days = args.count > 2 ? Double(args[2]) ?? 1 : 1
        let store = try Store(path: URL(fileURLWithPath: args[1]).appending(path: "db/genkan.sqlite").path)
        print(LinkReport.render(try await store.linkSamples(since: Date().addingTimeInterval(-days * 86_400))))
    case "brain-eval":
        guard args.count > 1 else { usage() }
        func flag(_ name: String) -> String? { args.firstIndex(of: name).flatMap { args.indices.contains($0 + 1) ? args[$0 + 1] : nil } }
        let cases = try JSONDecoder().decode([BrainEvalCase].self, from: Data(contentsOf: URL(fileURLWithPath: args[1])))
        if args.contains("--list") {   // check the file without any API call
            for c in cases { print("  \(c.id): \(c.actions.map(\.rawValue).joined(separator: "|"))") }
            print("\(cases.count) cases")
            exit(0)
        }
        guard let key = URLSessionClaudeTransport.loadKey() else { print("no API key (ANTHROPIC_API_KEY or ~/.config/anthropic/api_key)"); exit(1) }
        var config = BrainConfig()
        if let m = flag("--model") { config.turn.model = m }
        if let e = flag("--effort") { config.turn.effort = e }
        if let t = flag("--thinking") { config.turn.thinking = t }
        let brain = ButlerBrain(config: config, transport: URLSessionClaudeTransport(apiKey: key), householdNames: [])
        brain.aiReplies = !args.contains("--templates")
        let repeats = flag("--repeat").flatMap(Int.init) ?? 1
        print("brain-eval: \(cases.count) cases × \(repeats), \(config.turn.model) effort \(config.turn.effort)"
              + (config.turn.thinking.map { " thinking \($0)" } ?? "") + (brain.aiReplies ? "" : " (templates)"))
        let results = await BrainEval.run(cases, brain: brain, rules: .default, repeats: repeats) { r in
            let mark = r.passed ? "ok  " : "FAIL"
            let said = r.decision.map { "\($0.action.rawValue) 「\($0.say.joined(separator: " "))」" } ?? (r.error ?? "")
            print("  \(mark) \(r.caseId.padding(toLength: 28, withPad: " ", startingAt: 0)) \(r.firstSayMs.map { "\($0)" } ?? "-")/\(r.totalMs) ms  \(said)"
                  + (r.problems.isEmpty ? "" : "  ← " + r.problems.joined(separator: "; ")))
        }
        print(BrainEval.summary(results))
    case "latency":
        guard args.count > 1 else { usage() }
        let days = args.count > 2 ? Double(args[2]) ?? 7 : 7
        let since = Date().addingTimeInterval(-days * 86_400)
        let store = try Store(path: URL(fileURLWithPath: args[1]).appending(path: "db/genkan.sqlite").path)
        print("latency, last \(Int(days)) days (ms; audible = predicted at the door)")
        for row in LatencyLedger.summary(try await store.ledgerHops(since: since)) {
            print("  \(row.name.padding(toLength: 18, withPad: " ", startingAt: 0))  p50 \(row.p50)  p95 \(row.p95)  n=\(row.n)")
        }
        let calls = try await store.brainTimings(since: since)
        for (key, list) in Dictionary(grouping: calls, by: { "\($0.role) \($0.model)" }).sorted(by: { $0.key < $1.key }) {
            let ok = list.filter(\.ok)
            let first = LatencyLedger.summary(ok.map { LatencyLedger.Hop(name: "first", ms: $0.firstMs) }).first
            let total = LatencyLedger.summary(ok.map { LatencyLedger.Hop(name: "total", ms: $0.totalMs) }).first
            let cached = ok.filter { ($0.cacheRead ?? 0) > 0 }.count
            let known = ok.filter { $0.cacheRead != nil }.count
            let cancelled = list.filter(\.cancelled).count
            let failed = list.count - ok.count - cancelled
            print("  claude \(key): first p50 \(first?.p50 ?? -1) p95 \(first?.p95 ?? -1), total p50 \(total?.p50 ?? -1) p95 \(total?.p95 ?? -1), "
                  + "failed \(failed)/\(list.count - cancelled), cancelled \(cancelled), cache hits \(cached)/\(known)")
        }
    case "push-check":
        guard args.count > 1 else { usage() }
        let dir = URL(fileURLWithPath: args[1])
        guard let settings = PushSettings.load(secretsDir: dir) else { print("no readable apns.json in \(dir.path)"); exit(1) }
        let client = try APNsClient.make(settings: settings, secretsDir: dir)
        print("key \(settings.keyId), team \(settings.teamId), \(settings.production ? "production" : "sandbox"), topic \(settings.bundleId)")
        // A made-up device token: APNs answers BadDeviceToken only after the key and topic were accepted.
        let probe = try await client.alert(token: String(repeating: "0", count: 64),
                                           body: Data(#"{"aps":{"alert":"probe"}}"#.utf8), collapseId: nil)
        let auth = probe.reason ?? "\(probe.status)"
        print("provider token + topic: \(auth == "BadDeviceToken" ? "ok" : "REJECTED (\(auth))")")
        if settings.channels {
            do {
                let id = try await client.createChannel()
                try await client.deleteChannel(id)
                print("broadcast channels: ok")
            } catch {
                print("broadcast channels: FAILED (\(error))")
            }
        }
    case "transcribe":
        guard args.count > 1 else { usage() }
        let data = try Data(contentsOf: URL(fileURLWithPath: args[1]))
        let pcm = data.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
        let started = Date()
        let text = await DictationEngine.transcribe(pcm)
        print("\(text)  (\(String(format: "%.2f", Date().timeIntervalSince(started))) s)")
    default:
        usage()
    }
} catch {
    FileHandle.standardError.write(Data("genkanctl: \(error.localizedDescription)\n".utf8))
    exit(1)
}
