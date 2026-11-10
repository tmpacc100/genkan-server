import Foundation

/// Claude configuration per role (design §7.2). Every model is configurable; the default is Opus 5.5,
/// whose default effort is medium, so effort is always set explicitly.
public struct BrainConfig: Codable, Sendable {
    public struct Role: Codable, Sendable {
        public var model: String
        public var effort: String
        public var maxTokens: Int
        public var timeout: Double
        /// "disabled" or "between_tools" to skip up-front thinking (Haiku / Sonnet); nil leaves thinking adaptive.
        public var thinking: String?

        public init(model: String, effort: String, maxTokens: Int, timeout: Double, thinking: String? = nil) {
            self.model = model
            self.effort = effort
            self.maxTokens = maxTokens
            self.timeout = timeout
            self.thinking = thinking
        }
    }
    public var turn = Role(model: "claude-opus-5-5", effort: "low", maxTokens: 4096, timeout: 8)
    public var close = Role(model: "claude-opus-5-5", effort: "medium", maxTokens: 8192, timeout: 40)
    public var search = Role(model: "claude-opus-5-5", effort: "low", maxTokens: 8192, timeout: 20)
    public var nightly = Role(model: "claude-opus-5-5", effort: "medium", maxTokens: 8192, timeout: 60)
    public var enabled = true

    public init() {}
}

/// One server-sent event of the Messages API stream.
public struct SSEEvent: Sendable {
    public var event: String
    public var data: Data
}

public enum ClaudeError: Error, Sendable, Equatable {
    case http(Int, String)
    case egressBlocked(String)
    case refusal(String?)
    case truncated
    case noToolCall
    case timeout
    case noKey
}

/// The transport seam: the real API over URLSession, or a scripted mock in tests (design §4.1).
public protocol ClaudeTransport: Sendable {
    func send(_ body: Data) async throws -> AsyncThrowingStream<SSEEvent, Error>
}

/// Raw HTTP to the Messages API (no official Swift SDK). API version 2026-10-21: no sampling params,
/// adaptive thinking is implicit on Opus 5.5, server-side fallbacks opted in by default.
public final class URLSessionClaudeTransport: ClaudeTransport, @unchecked Sendable {
    private let key: String
    private let session: URLSession
    private let base: URL

    public init(apiKey: String, base: URL = URL(string: "https://api.anthropic.com")!) {
        key = apiKey
        self.base = base
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 60
        session = URLSession(configuration: c)
    }

    /// Reads the key once from the environment or `~/.config/anthropic/api_key` (mode checked).
    public static func loadKey() -> String? {
        if let env = ProcessInfo.processInfo.environment["ANTHROPIC_API_KEY"], !env.isEmpty { return env }
        let path = NSHomeDirectory() + "/.config/anthropic/api_key"
        guard let s = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
        let key = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return key.isEmpty ? nil : key
    }

    public func send(_ body: Data) async throws -> AsyncThrowingStream<SSEEvent, Error> {
        try EgressGate.check(body)
        var r = URLRequest(url: base.appending(path: "v1/messages"))
        r.httpMethod = "POST"
        r.setValue("application/json", forHTTPHeaderField: "content-type")
        r.setValue(key, forHTTPHeaderField: "x-api-key")
        r.setValue("2026-10-21", forHTTPHeaderField: "anthropic-version")
        r.setValue("server-side-fallback-2026-07-01", forHTTPHeaderField: "anthropic-beta")
        r.httpBody = body
        let (bytes, response) = try await session.bytes(for: r)
        guard let http = response as? HTTPURLResponse else { throw ClaudeError.http(0, "no response") }
        if http.statusCode != 200 {
            var text = ""
            for try await line in bytes.lines { text += line; if text.count > 2000 { break } }
            throw ClaudeError.http(http.statusCode, text)
        }
        return AsyncThrowingStream { cont in
            let task = Task {
                var event = "", data = ""
                do {
                    for try await line in bytes.lines {
                        if line.hasPrefix("event:") { event = line.dropFirst(6).trimmingCharacters(in: .whitespaces) }
                        else if line.hasPrefix("data:") {
                            data = String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces)
                            cont.yield(SSEEvent(event: event, data: Data(data.utf8)))
                            event = ""; data = ""
                        }
                    }
                    cont.finish()
                } catch {
                    cont.finish(throwing: error)
                }
            }
            cont.onTermination = { _ in task.cancel() }
        }
    }
}

/// Assembles one streamed response: the final tool input (after any server-side fallback), stop reason
/// and timings. Text and thinking are ignored; only the last tool call counts (§0.8.5).
public struct StreamedMessage: Sendable {
    public var toolName: String?
    public var toolInput: [String: Any] { (try? JSONSerialization.jsonObject(with: Data(toolJSON.utf8))) as? [String: Any] ?? [:] }
    public var toolJSON = ""
    public var stopReason: String?
    public var model: String?
    public var firstEventMs: Int?
    public var firstToolMs: Int?
    public var totalMs = 0
    public var usage = ""

    public static func collect(_ stream: AsyncThrowingStream<SSEEvent, Error>, started: Date,
                               onToolPartial: (@Sendable (String) -> Void)? = nil) async throws -> StreamedMessage {
        var m = StreamedMessage()
        var currentIsTool = false
        var partial = ""
        for try await e in stream {
            let ms = Int(Date().timeIntervalSince(started) * 1000)
            if m.firstEventMs == nil { m.firstEventMs = ms }
            guard let obj = try? JSONSerialization.jsonObject(with: e.data) as? [String: Any], let type = obj["type"] as? String else { continue }
            switch type {
            case "message_start":
                m.model = (obj["message"] as? [String: Any])?["model"] as? String
            case "content_block_start":
                let block = obj["content_block"] as? [String: Any]
                let btype = block?["type"] as? String
                if btype == "fallback" {
                    // A server-side fallback restarts the answer on another model: drop the declined attempt.
                    m.toolName = nil
                    m.toolJSON = ""
                }
                currentIsTool = btype == "tool_use"
                if currentIsTool { m.toolName = block?["name"] as? String; partial = "" }
            case "content_block_delta":
                if currentIsTool, let delta = obj["delta"] as? [String: Any], let pj = delta["partial_json"] as? String {
                    if m.firstToolMs == nil { m.firstToolMs = ms }
                    partial += pj
                    onToolPartial?(partial)
                }
            case "content_block_stop":
                if currentIsTool { m.toolJSON = partial; currentIsTool = false }
            case "message_delta":
                if let d = obj["delta"] as? [String: Any], let s = d["stop_reason"] as? String { m.stopReason = s }
                if let u = obj["usage"] { m.usage = String(decoding: (try? JSONSerialization.data(withJSONObject: u)) ?? Data(), as: UTF8.self) }
            case "error":
                throw ClaudeError.http(500, String(decoding: e.data, as: UTF8.self))
            default:
                break
            }
        }
        m.totalMs = Int(Date().timeIntervalSince(started) * 1000)
        if m.stopReason == "refusal" { throw ClaudeError.refusal(nil) }
        if m.stopReason == "max_tokens" { throw ClaudeError.truncated }
        return m
    }
}

/// Build a Messages API request body. Never sends temperature/top_p/top_k (400 on 2026-10-21) or a
/// thinking config (adaptive is implicit and cannot be disabled on Opus 5.5); never forces a tool.
public enum RequestBuilder {
    public static func body(role: BrainConfig.Role, system: String, tools: [[String: Any]], user: String) throws -> Data {
        var req: [String: Any] = [
            "model": role.model,
            "max_tokens": role.maxTokens,
            "stream": true,
            "output_config": ["effort": role.effort],
            "tools": tools,
            "tool_choice": ["type": "auto"],
            "system": [["type": "text", "text": system, "cache_control": ["type": "ephemeral"]]],
            "messages": [["role": "user", "content": [["type": "text", "text": user]]]],
        ]
        // Haiku has no server-side refusal fallback.
        if !role.model.contains("haiku") { req["fallbacks"] = "default" }
        if let t = role.thinking { req["thinking"] = ["type": t] }
        return Data(OrderedJSON.string(req).utf8)
    }
}

/// JSON with sorted keys (a stable prefix for prompt caching) except that `say` comes first, so Claude writes the
/// words for the door before anything else and the first sentence can be spoken while the rest is still streaming.
public enum OrderedJSON {
    static let first = ["say"]

    public static func string(_ v: Any) -> String {
        switch v {
        case let d as [String: Any]:
            let keys = d.keys.sorted { a, b in
                let ia = first.firstIndex(of: a) ?? Int.max, ib = first.firstIndex(of: b) ?? Int.max
                return ia != ib ? ia < ib : a < b
            }
            return "{" + keys.map { scalar($0) + ":" + string(d[$0]!) }.joined(separator: ",") + "}"
        case let a as [Any]:
            return "[" + a.map(string).joined(separator: ",") + "]"
        default:
            return scalar(v)
        }
    }

    private static func scalar(_ v: Any) -> String {
        if v is NSNull { return "null" }
        if let b = v as? Bool, type(of: v) == Bool.self { return b ? "true" : "false" }
        let data = (try? JSONSerialization.data(withJSONObject: v, options: [.fragmentsAllowed, .withoutEscapingSlashes])) ?? Data("null".utf8)
        return String(decoding: data, as: UTF8.self)
    }
}

/// Runtime egress check (design §6.6 layer 3, §0.8.8): every Claude body is text only.
public enum EgressGate {
    public static let maxBody = 64 * 1024

    public static func check(_ body: Data) throws {
        guard body.count <= maxBody else { throw ClaudeError.egressBlocked("body exceeds \(maxBody) bytes") }
        guard let obj = try? JSONSerialization.jsonObject(with: body) else { throw ClaudeError.egressBlocked("not JSON") }
        try walk(obj, path: "$")
    }

    private static let allowedBlockTypes: Set<String> = ["text", "tool_use", "tool_result", "thinking", "redacted_thinking", "fallback"]

    private static func walk(_ v: Any, path: String) throws {
        switch v {
        case let d as [String: Any]:
            if let t = d["type"] as? String, path.contains("messages"), d["text"] != nil || d["source"] != nil || d["content"] != nil,
               !allowedBlockTypes.contains(t) {
                throw ClaudeError.egressBlocked("content block type \(t) at \(path)")
            }
            if d["source"] != nil { throw ClaudeError.egressBlocked("media source at \(path)") }
            for (k, x) in d { try walk(x, path: path + "." + k) }
        case let a as [Any]:
            if a.count >= 16, a.allSatisfy({ $0 is Double || $0 is Float }), a.contains(where: { ($0 as? Double).map { $0 != $0.rounded() } ?? false }) {
                throw ClaudeError.egressBlocked("numeric vector at \(path)")
            }
            for (i, x) in a.enumerated() { try walk(x, path: path + "[\(i)]") }
        case let s as String:
            try checkString(s, path: path)
        default:
            break
        }
    }

    static func checkString(_ s: String, path: String) throws {
        if s.contains("data:image") || s.contains("data:audio") || s.contains(";base64,") { throw ClaudeError.egressBlocked("data URI at \(path)") }
        if s.contains("/Users/") || s.contains("/private/var/") || s.contains("var/media/") || s.contains("var/faces/") {
            throw ClaudeError.egressBlocked("file path at \(path)")
        }
        // Long base64-like runs (media smuggled as text).
        var run = 0
        for c in s.unicodeScalars {
            if CharacterSet.alphanumerics.contains(c) && c.isASCII || c == "+" || c == "/" || c == "=" { run += 1 } else { run = 0 }
            if run >= 128 { throw ClaudeError.egressBlocked("base64-like run at \(path)") }
        }
    }
}
