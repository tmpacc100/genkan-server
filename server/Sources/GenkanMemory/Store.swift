import Foundation
import GenkanCore
import GenkanWire
import SQLite3

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

public enum StoreError: Error, Sendable { case open(String), sql(String) }

/// The home server's memory: visits, transcripts, the append-only event log, Claude calls and the
/// Japanese full-text index (design §8). Raw SQLite3, one actor owns the connection.
public actor Store {
    private var db: OpaquePointer?
    public let path: String

    public init(path: String) throws {
        self.path = path
        var handle: OpaquePointer?
        guard sqlite3_open_v2(path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else {
            throw StoreError.open(path)
        }
        db = handle
        try Self.migrate(handle)
    }

    private static func migrate(_ db: OpaquePointer?) throws {
        let sql = """
        PRAGMA journal_mode=WAL;
        PRAGMA synchronous=NORMAL;
        CREATE TABLE IF NOT EXISTS visit(
          id TEXT PRIMARY KEY, pressed_at REAL NOT NULL, ended_at REAL, role TEXT, company TEXT, purpose TEXT,
          visitor_name TEXT, message TEXT, headline TEXT, line TEXT, phase TEXT, outcome TEXT, owner_joined INTEGER,
          owner_at_door INTEGER, takeover_at REAL, quiet_line TEXT, summary TEXT, owner_away INTEGER, simulated INTEGER,
          turns INTEGER, snapshot TEXT, has_thumb INTEGER DEFAULT 0);
        CREATE INDEX IF NOT EXISTS visit_pressed ON visit(pressed_at);
        CREATE TABLE IF NOT EXISTS utterance(
          id INTEGER PRIMARY KEY AUTOINCREMENT, visit_id TEXT NOT NULL, speaker TEXT, text TEXT, at REAL,
          sentence_id TEXT, cut_at_char INTEGER, delivered_at REAL, final INTEGER DEFAULT 1);
        CREATE INDEX IF NOT EXISTS utterance_visit ON utterance(visit_id, id);
        CREATE TABLE IF NOT EXISTS events(
          id INTEGER PRIMARY KEY AUTOINCREMENT, visit_id TEXT, mono INTEGER, wall REAL, kind TEXT, body TEXT);
        CREATE TABLE IF NOT EXISTS brain_call(
          id INTEGER PRIMARY KEY AUTOINCREMENT, visit_id TEXT, role TEXT, model TEXT, effort TEXT, request TEXT,
          response TEXT, ttft_ms INTEGER, total_ms INTEGER, ok INTEGER, egress TEXT, at REAL);
        CREATE TABLE IF NOT EXISTS link_sample(at REAL, kind TEXT, value INTEGER);
        CREATE INDEX IF NOT EXISTS link_sample_at ON link_sample(at);
        CREATE TABLE IF NOT EXISTS presence_span(id INTEGER PRIMARY KEY AUTOINCREMENT, start REAL, end REAL, state TEXT, source TEXT);
        CREATE TABLE IF NOT EXISTS device(id TEXT PRIMARY KEY, kind TEXT, name TEXT, token_hash TEXT, created_at REAL, last_seen REAL);
        CREATE TABLE IF NOT EXISTS nightly(day TEXT PRIMARY KEY, text TEXT, visit_ids TEXT, created_at REAL);
        CREATE TABLE IF NOT EXISTS rule_set(version INTEGER PRIMARY KEY, json TEXT, created_at REAL);
        CREATE VIRTUAL TABLE IF NOT EXISTS visit_words USING fts5(visit_id UNINDEXED, words, tokenize='unicode61');
        CREATE VIRTUAL TABLE IF NOT EXISTS visit_tri USING fts5(visit_id UNINDEXED, text, tokenize='trigram');
        """
        var err: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(db, sql, nil, nil, &err) != SQLITE_OK {
            let msg = err.map { String(cString: $0) } ?? "migrate"
            sqlite3_free(err)
            throw StoreError.sql(msg)
        }
        // Columns added after the first schema; ALTER fails harmlessly when they exist.
        for column in ["identity_id TEXT", "identity_label TEXT", "parcel INTEGER"] {
            sqlite3_exec(db, "ALTER TABLE visit ADD COLUMN \(column)", nil, nil, nil)
        }
        for column in ["usage TEXT", "first_say_ms INTEGER"] {
            sqlite3_exec(db, "ALTER TABLE brain_call ADD COLUMN \(column)", nil, nil, nil)
        }
    }

    // MARK: Statement helpers

    private func exec(_ sql: String, _ binds: [SQLValue] = []) throws {
        let stmt = try prepare(sql, binds)
        defer { sqlite3_finalize(stmt) }
        let rc = sqlite3_step(stmt)
        guard rc == SQLITE_DONE || rc == SQLITE_ROW else { throw StoreError.sql(String(cString: sqlite3_errmsg(db))) }
    }

    private func query(_ sql: String, _ binds: [SQLValue] = []) throws -> [[String: SQLValue]] {
        let stmt = try prepare(sql, binds)
        defer { sqlite3_finalize(stmt) }
        var rows: [[String: SQLValue]] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            var row: [String: SQLValue] = [:]
            for i in 0..<sqlite3_column_count(stmt) {
                let name = String(cString: sqlite3_column_name(stmt, i))
                switch sqlite3_column_type(stmt, i) {
                case SQLITE_INTEGER: row[name] = .int(Int(sqlite3_column_int64(stmt, i)))
                case SQLITE_FLOAT: row[name] = .double(sqlite3_column_double(stmt, i))
                case SQLITE_TEXT: row[name] = .text(String(cString: sqlite3_column_text(stmt, i)))
                default: row[name] = .null
                }
            }
            rows.append(row)
        }
        return rows
    }

    private func prepare(_ sql: String, _ binds: [SQLValue]) throws -> OpaquePointer? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw StoreError.sql(String(cString: sqlite3_errmsg(db))) }
        for (i, b) in binds.enumerated() {
            let idx = Int32(i + 1)
            switch b {
            case .null: sqlite3_bind_null(stmt, idx)
            case .int(let v): sqlite3_bind_int64(stmt, idx, sqlite3_int64(v))
            case .double(let v): sqlite3_bind_double(stmt, idx, v)
            case .text(let v): sqlite3_bind_text(stmt, idx, v, -1, SQLITE_TRANSIENT)
            }
        }
        return stmt
    }

    // MARK: Visits

    public func upsert(_ s: VisitSnapshot, simulated: Bool, ownerAway: Bool?) throws {
        let json = String(decoding: (try? JSONEncoder().encode(s)) ?? Data(), as: UTF8.self)
        try exec("""
            INSERT INTO visit(id, pressed_at, ended_at, role, company, purpose, visitor_name, message, headline, line, phase, outcome,
              owner_joined, owner_at_door, takeover_at, quiet_line, owner_away, simulated, turns, snapshot)
            VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
            ON CONFLICT(id) DO UPDATE SET ended_at=excluded.ended_at, role=excluded.role, company=excluded.company,
              purpose=excluded.purpose, visitor_name=excluded.visitor_name, message=excluded.message, headline=excluded.headline,
              line=excluded.line, phase=excluded.phase, outcome=excluded.outcome, owner_joined=excluded.owner_joined,
              owner_at_door=excluded.owner_at_door, takeover_at=excluded.takeover_at, quiet_line=excluded.quiet_line,
              owner_away=COALESCE(visit.owner_away, excluded.owner_away), turns=excluded.turns, snapshot=excluded.snapshot
            """, [.text(s.id), .double(s.pressedAt.timeIntervalSince1970), .optDouble(s.endedAt?.timeIntervalSince1970),
                  .text(s.role.rawValue), .opt(s.company), .opt(s.purpose), .opt(s.visitorName), .opt(s.message),
                  .text(s.headline), .text(s.line), .text(s.phase.rawValue), .opt(s.outcome?.rawValue),
                  .int(s.ownerJoined ? 1 : 0), .int(s.ownerAtDoor ? 1 : 0), .optDouble(s.takeoverAt?.timeIntervalSince1970),
                  .text(s.outcome == nil ? "" : s.quietLine), ownerAway.map { .int($0 ? 1 : 0) } ?? .null,
                  .int(simulated ? 1 : 0), .int(s.turns), .text(json)])
    }

    /// Visits that never ended (genkand stopped mid-visit), oldest first.
    public func openVisits() throws -> [VisitSnapshot] {
        try query("SELECT snapshot FROM visit WHERE ended_at IS NULL ORDER BY pressed_at", []).compactMap { row in
            guard case .text(let json)? = row["snapshot"] else { return nil }
            return try? JSONDecoder().decode(VisitSnapshot.self, from: Data(json.utf8))
        }
    }

    /// Wall time of the last logged event of a visit.
    public func lastEventWall(visitId: VisitID) throws -> Date? {
        switch try query("SELECT MAX(wall) AS t FROM events WHERE visit_id=?", [.text(visitId)]).first?["t"] {
        case .double(let t)?: return Date(timeIntervalSince1970: t)
        case .int(let t)?: return Date(timeIntervalSince1970: Double(t))
        default: return nil
        }
    }

    public func setSummary(_ visitId: VisitID, _ summary: String) throws {
        try exec("UPDATE visit SET summary=? WHERE id=?", [.text(summary), .text(visitId)])
    }

    /// Perception's results for a visit: who it was (owner-facing label) and whether a parcel was left.
    public func setIdentity(_ visitId: VisitID, identityId: String?, label: String?) throws {
        try exec("UPDATE visit SET identity_id=?, identity_label=? WHERE id=?", [.opt(identityId), .opt(label), .text(visitId)])
    }

    /// 「この人を忘れる」: remove a forgotten person's label from a visit's text and its search index.
    public func redact(visitId: VisitID, _ label: String, with replacement: String) throws {
        for col in ["headline", "line", "quiet_line", "summary", "snapshot"] {
            try exec("UPDATE visit SET \(col)=replace(\(col), ?, ?) WHERE id=?", [.text(label), .text(replacement), .text(visitId)])
        }
        try exec("UPDATE visit_tri SET text=replace(text, ?, ?) WHERE visit_id=?", [.text(label), .text(replacement), .text(visitId)])
        try exec("UPDATE visit_words SET words=replace(words, ?, ?) WHERE visit_id=?", [.text(label), .text(replacement), .text(visitId)])
    }

    public func setParcel(_ visitId: VisitID, _ left: Bool) throws {
        try exec("UPDATE visit SET parcel=? WHERE id=?", [.int(left ? 1 : 0), .text(visitId)])
    }

    /// Visits where a given face was at the door, newest first.
    public func visits(identityId: String, limit: Int = 50) throws -> [VisitDTO] {
        try query("SELECT * FROM visit WHERE identity_id=? ORDER BY pressed_at DESC LIMIT ?", [.text(identityId), .int(limit)]).map(Self.dto)
    }

    public func setThumb(_ visitId: VisitID) throws {
        try exec("UPDATE visit SET has_thumb=1 WHERE id=?", [.text(visitId)])
    }

    public func visits(limit: Int = 50, before: Date? = nil) throws -> [VisitDTO] {
        let rows = try query("SELECT * FROM visit WHERE pressed_at < ? ORDER BY pressed_at DESC LIMIT ?",
                             [.double((before ?? Date.distantFuture).timeIntervalSince1970), .int(limit)])
        return rows.map(Self.dto)
    }

    public func visit(_ id: VisitID, withUtterances: Bool = true) throws -> VisitDTO? {
        guard let row = try query("SELECT * FROM visit WHERE id=?", [.text(id)]).first else { return nil }
        var dto = Self.dto(row)
        if withUtterances { dto.utterances = try utterances(visitId: id, after: 0) }
        return dto
    }

    public func visitsBetween(_ from: Date, _ to: Date) throws -> [VisitDTO] {
        try query("SELECT * FROM visit WHERE pressed_at >= ? AND pressed_at < ? ORDER BY pressed_at",
                  [.double(from.timeIntervalSince1970), .double(to.timeIntervalSince1970)]).map(Self.dto)
    }

    /// Retention: visits pressed before `date` go with their transcript, events and search index.
    /// Returns their ids so the caller can delete their media.
    @discardableResult
    public func deleteVisits(before date: Date) throws -> [VisitID] {
        let ids = try query("SELECT id FROM visit WHERE pressed_at < ?", [.double(date.timeIntervalSince1970)]).compactMap { $0["id"]?.string }
        for id in ids {
            for table in ["utterance", "events"] { try exec("DELETE FROM \(table) WHERE visit_id=?", [.text(id)]) }
            try exec("DELETE FROM visit_words WHERE visit_id=?", [.text(id)])
            try exec("DELETE FROM visit_tri WHERE visit_id=?", [.text(id)])
            try exec("DELETE FROM visit WHERE id=?", [.text(id)])
        }
        return ids
    }

    static func dto(_ r: [String: SQLValue]) -> VisitDTO {
        var d = VisitDTO(id: r["id"]?.string ?? "", pressedAt: r["pressed_at"]?.double.map { Date(timeIntervalSince1970: $0) },
                 endedAt: r["ended_at"]?.double.map { Date(timeIntervalSince1970: $0) },
                 role: VisitorRole(rawValue: r["role"]?.string ?? "") ?? .unknown,
                 company: r["company"]?.string, purpose: r["purpose"]?.string,
                 headline: r["headline"]?.string ?? "来客", line: r["line"]?.string ?? "",
                 phase: VisitPhase(rawValue: r["phase"]?.string ?? "") ?? .done,
                 outcome: (r["outcome"]?.string).flatMap(VisitOutcome.init(rawValue:)),
                 ownerJoined: (r["owner_joined"]?.int ?? 0) == 1, summary: r["summary"]?.string,
                 identityLabel: r["identity_label"]?.string, simulated: (r["simulated"]?.int ?? 0) == 1,
                 parcelLeft: r["parcel"]?.int.map { $0 == 1 })
        d.message = r["message"]?.string
        return d
    }

    // MARK: Utterances

    @discardableResult
    public func append(_ u: UtteranceRecord) throws -> Int {
        try exec("INSERT INTO utterance(visit_id, speaker, text, at, sentence_id) VALUES(?,?,?,?,?)",
                 [.text(u.visitId), .text(u.speaker.rawValue), .text(u.text), .double(u.at.timeIntervalSince1970), .opt(u.sentenceId)])
        return Int(sqlite3_last_insert_rowid(db))
    }

    public func markCut(visitId: VisitID, sentenceId: String, heardChars: Int) throws {
        try exec("UPDATE utterance SET cut_at_char=? WHERE visit_id=? AND sentence_id=?", [.int(heardChars), .text(visitId), .text(sentenceId)])
    }

    public func markDelivered(visitId: VisitID, sentenceId: String, at: Date) throws {
        try exec("UPDATE utterance SET delivered_at=? WHERE visit_id=? AND sentence_id=?",
                 [.double(at.timeIntervalSince1970), .text(visitId), .text(sentenceId)])
    }

    public func utterance(visitId: VisitID, sentenceId: String) throws -> UtteranceDTO? {
        try query("SELECT * FROM utterance WHERE visit_id=? AND sentence_id=?", [.text(visitId), .text(sentenceId)]).first.map(Self.utt)
    }

    public func utterances(visitId: VisitID, after: Int) throws -> [UtteranceDTO] {
        try query("SELECT * FROM utterance WHERE visit_id=? AND id>? ORDER BY id", [.text(visitId), .int(after)]).map(Self.utt)
    }

    /// The Watch's caption feed: the utterances after `after`, preceded by the last `refresh` already sent, because a
    /// takeover cut or a 「届いた」 mark changes a sentence in place after it was first delivered.
    public func captionFeed(visitId: VisitID, after: Int, refresh: Int = 3) throws -> [UtteranceDTO] {
        let seen = try query("SELECT * FROM (SELECT * FROM utterance WHERE visit_id=? AND id<=? ORDER BY id DESC LIMIT ?) ORDER BY id",
                             [.text(visitId), .int(after), .int(refresh)]).map(Self.utt)
        return seen + (try utterances(visitId: visitId, after: after))
    }

    static func utt(_ r: [String: SQLValue]) -> UtteranceDTO {
        UtteranceDTO(id: r["id"]?.int ?? 0, visitId: r["visit_id"]?.string ?? "",
                     speaker: Speaker(rawValue: r["speaker"]?.string ?? "") ?? .system, text: r["text"]?.string ?? "",
                     at: Date(timeIntervalSince1970: r["at"]?.double ?? 0), cutAtChar: r["cut_at_char"]?.int,
                     deliveredAt: r["delivered_at"]?.double.map { Date(timeIntervalSince1970: $0) })
    }

    // MARK: Event log (design §5.7)

    public func appendEvent(visitId: VisitID?, mono: UInt64, wall: Date, kind: String, body: String) throws {
        try exec("INSERT INTO events(visit_id, mono, wall, kind, body) VALUES(?,?,?,?,?)",
                 [.opt(visitId), .int(Int(truncatingIfNeeded: mono)), .double(wall.timeIntervalSince1970), .text(kind), .text(body)])
    }

    public func events(visitId: VisitID) throws -> [(mono: Int, wall: Double, kind: String, body: String)] {
        try query("SELECT mono, wall, kind, body FROM events WHERE visit_id=? ORDER BY id", [.text(visitId)]).map {
            ($0["mono"]?.int ?? 0, $0["wall"]?.double ?? 0, $0["kind"]?.string ?? "", $0["body"]?.string ?? "")
        }
    }

    // MARK: Brain calls (送信ログ)

    public func recordBrainCall(visitId: VisitID?, role: String, model: String, effort: String, request: String,
                                response: String, ttftMs: Int, totalMs: Int, ok: Bool, usage: String = "",
                                firstSayMs: Int? = nil) throws {
        try exec("INSERT INTO brain_call(visit_id, role, model, effort, request, response, ttft_ms, total_ms, ok, egress, at, usage, first_say_ms) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?)",
                 [.opt(visitId), .text(role), .text(model), .text(effort), .text(request), .text(response), .int(ttftMs), .int(totalMs),
                  .int(ok ? 1 : 0), .text("passed"), .double(Date().timeIntervalSince1970), .text(usage), firstSayMs.map { .int($0) } ?? .null])
    }

    /// Latency hops logged since `date` (events of kind `ledger`).
    public func ledgerHops(since date: Date) throws -> [LatencyLedger.Hop] {
        try query("SELECT body FROM events WHERE kind='ledger' AND wall >= ?", [.double(date.timeIntervalSince1970)]).compactMap {
            guard let body = $0["body"]?.string else { return nil }
            return try? JSONDecoder().decode(LatencyLedger.Hop.self, from: Data(body.utf8))
        }
    }

    // MARK: Doorbell link (Wi-Fi signal and outages)

    /// `kind` is "wifi" (value = signal as the device reports it), "offline" or "online" (value 0).
    public func recordLinkSample(kind: String, value: Int, at: Date) throws {
        try exec("INSERT INTO link_sample(at, kind, value) VALUES(?,?,?)", [.double(at.timeIntervalSince1970), .text(kind), .int(value)])
    }

    public func linkSamples(since date: Date) throws -> [LinkSample] {
        try query("SELECT at, kind, value FROM link_sample WHERE at >= ? ORDER BY at", [.double(date.timeIntervalSince1970)]).map {
            LinkSample(at: Date(timeIntervalSince1970: $0["at"]?.double ?? 0), kind: $0["kind"]?.string ?? "", value: $0["value"]?.int ?? 0)
        }
    }

    public func pruneLinkSamples(before date: Date) throws {
        try exec("DELETE FROM link_sample WHERE at < ?", [.double(date.timeIntervalSince1970)])
    }

    /// Claude timings since `date`: role, model, first sentence (or first tool delta) and total ms, cache-read tokens.
    public func brainTimings(since date: Date) throws -> [BrainTiming] {
        try query("SELECT role, model, ok, ttft_ms, first_say_ms, total_ms, usage, response FROM brain_call WHERE at >= ?",
                  [.double(date.timeIntervalSince1970)]).map { r in
            let usage = (r["usage"]?.string).flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
            return BrainTiming(role: r["role"]?.string ?? "?", model: r["model"]?.string ?? "?", ok: r["ok"]?.int == 1,
                               firstMs: r["first_say_ms"]?.int ?? r["ttft_ms"]?.int ?? -1, totalMs: r["total_ms"]?.int ?? -1,
                               cacheRead: usage?["cache_read_input_tokens"] as? Int,
                               cancelled: r["ok"]?.int != 1 && ["cancelled", "CancellationError()"].contains(r["response"]?.string ?? ""))
        }
    }

    public func brainCalls(limit: Int = 50) throws -> [[String: String]] {
        try query("SELECT * FROM brain_call ORDER BY id DESC LIMIT ?", [.int(limit)]).map { row in
            row.mapValues { $0.string ?? $0.int.map(String.init) ?? $0.double.map { String($0) } ?? "" }
        }
    }

    // MARK: Full-text index (design §8.2)

    public func index(visitId: VisitID, document: String) throws {
        let words = JapaneseText.indexWords(document).joined(separator: " ")
        try exec("DELETE FROM visit_words WHERE visit_id=?", [.text(visitId)])
        try exec("DELETE FROM visit_tri WHERE visit_id=?", [.text(visitId)])
        try exec("INSERT INTO visit_words(visit_id, words) VALUES(?,?)", [.text(visitId), .text(words)])
        try exec("INSERT INTO visit_tri(visit_id, text) VALUES(?,?)", [.text(visitId), .text(JapaneseText.fold(document))])
    }

    /// Visit ids ranked by full-text relevance for the given terms (OR), from both indexes.
    public func textHits(_ terms: [String]) throws -> [VisitID: Double] {
        var scores: [VisitID: Double] = [:]
        let folded = terms.map(JapaneseText.fold).filter { !$0.isEmpty }
        let wordTerms = folded.map { "\"\($0.replacingOccurrences(of: "\"", with: ""))\"" }
        if !wordTerms.isEmpty {
            for r in (try? query("SELECT visit_id, bm25(visit_words) AS s FROM visit_words WHERE visit_words MATCH ?", [.text(wordTerms.joined(separator: " OR "))])) ?? [] {
                if let id = r["visit_id"]?.string { scores[id, default: 0] += -(r["s"]?.double ?? 0) + 1 }
            }
        }
        for t in folded where t.count >= 3 {
            for r in (try? query("SELECT visit_id FROM visit_tri WHERE visit_tri MATCH ?", [.text("\"\(t)\"")])) ?? [] {
                if let id = r["visit_id"]?.string { scores[id, default: 0] += 1 }
            }
        }
        for t in folded where t.count < 3 {
            let like = "%\(t)%"
            for r in try query("SELECT id FROM visit WHERE quiet_line LIKE ? OR company LIKE ? OR purpose LIKE ? OR headline LIKE ?",
                               [.text(like), .text(like), .text(like), .text(like)]) {
                if let id = r["id"]?.string { scores[id, default: 0] += 0.5 }
            }
        }
        return scores
    }

    // MARK: Presence and summaries

    public func recordPresence(state: String, source: String, at: Date) throws {
        try exec("UPDATE presence_span SET end=? WHERE end IS NULL", [.double(at.timeIntervalSince1970)])
        try exec("INSERT INTO presence_span(start, end, state, source) VALUES(?, NULL, ?, ?)", [.double(at.timeIntervalSince1970), .text(state), .text(source)])
    }

    public func presence(at: Date) throws -> String? {
        try query("SELECT state FROM presence_span WHERE start <= ? AND (end IS NULL OR end > ?) ORDER BY start DESC LIMIT 1",
                  [.double(at.timeIntervalSince1970), .double(at.timeIntervalSince1970)]).first?["state"]?.string
    }

    public func awaySpans(from: Date, to: Date) throws -> [(start: Date, end: Date)] {
        try query("SELECT start, COALESCE(end, ?) AS e FROM presence_span WHERE state='away' AND start < ? AND COALESCE(end, ?) > ? ORDER BY start",
                  [.double(to.timeIntervalSince1970), .double(to.timeIntervalSince1970), .double(to.timeIntervalSince1970), .double(from.timeIntervalSince1970)])
            .map { (Date(timeIntervalSince1970: max($0["start"]?.double ?? 0, from.timeIntervalSince1970)),
                    Date(timeIntervalSince1970: min($0["e"]?.double ?? 0, to.timeIntervalSince1970))) }
    }

    public func saveNightly(day: String, text: String, visitIds: [VisitID]) throws {
        try exec("INSERT OR REPLACE INTO nightly(day, text, visit_ids, created_at) VALUES(?,?,?,?)",
                 [.text(day), .text(text), .text(visitIds.joined(separator: ",")), .double(Date().timeIntervalSince1970)])
    }

    public func nightly(day: String) throws -> (text: String, visitIds: [VisitID])? {
        guard let r = try query("SELECT text, visit_ids FROM nightly WHERE day=?", [.text(day)]).first else { return nil }
        return (r["text"]?.string ?? "", (r["visit_ids"]?.string ?? "").split(separator: ",").map(String.init))
    }

    // MARK: House rules (versioned)

    public func saveRules(_ r: HouseRules) throws {
        let json = String(decoding: try JSONEncoder().encode(r), as: UTF8.self)
        try exec("INSERT OR REPLACE INTO rule_set(version, json, created_at) VALUES(?,?,?)",
                 [.int(r.version), .text(json), .double(Date().timeIntervalSince1970)])
    }

    public func latestRules() throws -> HouseRules? {
        guard let j = try query("SELECT json FROM rule_set ORDER BY version DESC LIMIT 1").first?["json"]?.string else { return nil }
        return try? JSONDecoder().decode(HouseRules.self, from: Data(j.utf8))
    }

    // MARK: Devices (pairing tokens, stored hashed)

    public func addDevice(id: String, kind: String, name: String, tokenHash: String) throws {
        try exec("INSERT OR REPLACE INTO device(id, kind, name, token_hash, created_at, last_seen) VALUES(?,?,?,?,?,?)",
                 [.text(id), .text(kind), .text(name), .text(tokenHash), .double(Date().timeIntervalSince1970), .double(Date().timeIntervalSince1970)])
    }

    public func device(tokenHash: String) throws -> (id: String, kind: String)? {
        guard let r = try query("SELECT id, kind FROM device WHERE token_hash=?", [.text(tokenHash)]).first else { return nil }
        return (r["id"]?.string ?? "", r["kind"]?.string ?? "")
    }
}

public struct LinkSample: Sendable, Equatable {
    public var at: Date
    public var kind: String
    public var value: Int
}

public struct BrainTiming: Sendable, Equatable {
    public var role: String
    public var model: String
    public var ok: Bool
    public var firstMs: Int
    public var totalMs: Int
    public var cacheRead: Int?
    /// Cancelled on purpose (superseded by newer speech): neither a success nor a failure.
    public var cancelled: Bool = false
}

public enum SQLValue: Sendable, Equatable {
    case null, int(Int), double(Double), text(String)

    static func opt(_ s: String?) -> SQLValue { s.map { .text($0) } ?? .null }
    static func optDouble(_ d: Double?) -> SQLValue { d.map { .double($0) } ?? .null }

    var string: String? { if case .text(let s) = self { return s }; return nil }
    var int: Int? {
        switch self {
        case .int(let i): i
        case .double(let d): Int(d)
        default: nil
        }
    }
    var double: Double? {
        switch self {
        case .double(let d): d
        case .int(let i): Double(i)
        default: nil
        }
    }
}
