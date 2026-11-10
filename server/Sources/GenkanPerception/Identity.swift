import Foundation
import GenkanCore
import GenkanWire
import SQLite3

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// Identity thresholds (design §0.8.7, measured on the sim stills). Loaded from `config/perception.json`.
public struct PerceptionConfig: Codable, Sendable {
    public var known = 0.45
    public var likely = 0.38
    public var returning = 0.40
    /// A hedged 「以前にも来た方かも」 between this and `returning`, only with a wide margin; never learned from.
    public var likelyStranger = 0.335
    public var likelyMargin = 0.08
    public var margin = 0.03
    public var minFrames = 2
    public var maxExemplars = 24
    public var courierExpiryDays = 60.0
    public var regularExpiryDays = 180.0
    public var strangerExpiryDays = 30.0
    /// Frames sampled per visit and the gap between them.
    public var framesPerVisit = 6
    public var frameIntervalMs = 600
    /// Decoded-stream sampling (when ffmpeg is available): how long, how many frames per second, and how
    /// many of the widest faces to keep for matching.
    public var feedSeconds = 12.0
    public var feedFps = 4
    public var maxSightings = 12

    public init() {}

    public static func load(_ url: URL) -> PerceptionConfig {
        guard let data = try? Data(contentsOf: url),
              let file = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return PerceptionConfig() }
        var merged = (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(PerceptionConfig())) as? [String: Any]) ?? [:]
        for (k, v) in file { merged[k] = v }
        guard let out = try? JSONSerialization.data(withJSONObject: merged) else { return PerceptionConfig() }
        return (try? JSONDecoder().decode(PerceptionConfig.self, from: out)) ?? PerceptionConfig()
    }
}

/// A face the house remembers: a household member, a courier who has delivered here, or a stranger who
/// has been to the door before.
public struct Identity: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var kind: IdentityKind
    public var displayName: String?
    public var company: String?
    public var createdAt: Date
    public var lastSeen: Date?
    public var expiresAt: Date?
    public var visits: Int
    /// Distinct days this face came to the door, newest first (a courier seen on two days is a regular).
    public var days: [String]
    public var pinned: Bool
}

/// The pure decision rule (design §6.3 with §0.8.7 thresholds): per frame, the best cosine to each
/// identity's exemplars; an identity wins when it clears the bar on enough frames with a margin over the
/// runner-up.
public enum IdentityMatcher {
    public struct Result: Sendable, Equatable {
        public var identityId: String?
        public var decision: IdentityDecision
        public var score: Double
        public var frames: Int
    }

    public static func decide(frames: [[Float]], gallery: [String: [[Float]]], kinds: [String: IdentityKind],
                              config: PerceptionConfig) -> Result {
        guard !frames.isEmpty else { return Result(identityId: nil, decision: .new, score: 0, frames: 0) }
        var perIdentity: [(id: String, scores: [Double])] = []
        for (id, exemplars) in gallery where !exemplars.isEmpty {
            let scores = frames.map { f in exemplars.map { cosine(f, $0) }.max() ?? -1 }
            perIdentity.append((id, scores))
        }
        guard !perIdentity.isEmpty else { return Result(identityId: nil, decision: .new, score: 0, frames: frames.count) }
        // Rank by the median frame score so one lucky frame cannot carry an identity.
        func median(_ xs: [Double]) -> Double { let s = xs.sorted(); return s[s.count / 2] }
        let ranked = perIdentity.map { (id: $0.id, scores: $0.scores, med: median($0.scores)) }.sorted { $0.med > $1.med }
        let best = ranked[0]
        let runnerUp = ranked.count > 1 ? ranked[1].med : -1
        let need = min(config.minFrames, frames.count)
        let kind = kinds[best.id] ?? .stranger
        let bar = kind == .stranger ? config.returning : config.known
        let above = best.scores.filter { $0 >= bar }.count
        if above >= need && best.med - runnerUp >= config.margin {
            return Result(identityId: best.id, decision: .known, score: best.med, frames: frames.count)
        }
        if kind != .stranger, best.med >= config.likely, best.med - runnerUp >= config.margin {
            return Result(identityId: best.id, decision: .likely, score: best.med, frames: frames.count)
        }
        if kind == .stranger, best.med >= config.likelyStranger, best.med - runnerUp >= config.likelyMargin,
           best.scores.filter({ $0 >= config.likelyStranger }).count >= need {
            return Result(identityId: best.id, decision: .likely, score: best.med, frames: frames.count)
        }
        return Result(identityId: nil, decision: .new, score: best.med, frames: frames.count)
    }

    /// Keep at most `max` exemplars, dropping the one most similar to another (a cheap k-center).
    public static func prune(_ exemplars: [[Float]], max: Int) -> [Int] {
        var keep = Array(exemplars.indices)
        while keep.count > max {
            var worst = keep[0], worstScore = -2.0
            for i in keep {
                let nearest = keep.filter { $0 != i }.map { cosine(exemplars[i], exemplars[$0]) }.max() ?? -1
                if nearest > worstScore { worstScore = nearest; worst = i }
            }
            keep.removeAll { $0 == worst }
        }
        return keep
    }
}

/// Faces live in their own database (`var/faces.sqlite`), apart from visits and transcripts, so the whole
/// biometric store can be wiped in one step. Nothing here is ever sent anywhere.
public actor FaceGallery {
    private var db: OpaquePointer?
    private var cache: [String: [[Float]]] = [:]
    private var identities: [String: Identity] = [:]
    public let config: PerceptionConfig
    private let calendar: Calendar

    public init(path: String, config: PerceptionConfig, calendar: Calendar = .tokyo) throws {
        self.config = config
        self.calendar = calendar
        var handle: OpaquePointer?
        guard sqlite3_open_v2(path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else {
            throw FaceEngineError.modelMissing(path)
        }
        db = handle
        let schema = """
        PRAGMA journal_mode=WAL;
        CREATE TABLE IF NOT EXISTS identity(id TEXT PRIMARY KEY, json TEXT NOT NULL);
        CREATE TABLE IF NOT EXISTS sample(id INTEGER PRIMARY KEY AUTOINCREMENT, identity_id TEXT NOT NULL, embedding BLOB NOT NULL,
          chip BLOB, quality REAL, at REAL, visit_id TEXT, source TEXT);
        CREATE INDEX IF NOT EXISTS sample_identity ON sample(identity_id);
        CREATE TABLE IF NOT EXISTS sighting(visit_id TEXT PRIMARY KEY, identity_id TEXT, decision TEXT, score REAL, at REAL);
        CREATE TABLE IF NOT EXISTS pending(visit_id TEXT NOT NULL, embedding BLOB NOT NULL, chip BLOB, quality REAL, at REAL);
        CREATE TABLE IF NOT EXISTS forgotten(id TEXT PRIMARY KEY, at REAL);
        """
        sqlite3_exec(handle, schema, nil, nil, nil)
        let (ids, samples) = Self.loadAll(handle)
        identities = ids
        cache = samples
    }

    private static func loadAll(_ db: OpaquePointer?) -> ([String: Identity], [String: [[Float]]]) {
        var ids: [String: Identity] = [:]
        var samples: [String: [[Float]]] = [:]
        var stmt: OpaquePointer?
        sqlite3_prepare_v2(db, "SELECT json FROM identity", -1, &stmt, nil)
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let t = sqlite3_column_text(stmt, 0), let i = try? JSONDecoder().decode(Identity.self, from: Data(String(cString: t).utf8)) {
                ids[i.id] = i
            }
        }
        sqlite3_finalize(stmt)
        sqlite3_prepare_v2(db, "SELECT identity_id, embedding FROM sample ORDER BY id", -1, &stmt, nil)
        while sqlite3_step(stmt) == SQLITE_ROW {
            let id = String(cString: sqlite3_column_text(stmt, 0))
            samples[id, default: []].append(blobFloats(stmt, 1))
        }
        sqlite3_finalize(stmt)
        return (ids, samples)
    }

    private static func blobFloats(_ stmt: OpaquePointer?, _ col: Int32) -> [Float] {
        let n = Int(sqlite3_column_bytes(stmt, col)) / MemoryLayout<Float>.size
        guard n > 0, let p = sqlite3_column_blob(stmt, col) else { return [] }
        return Array(UnsafeBufferPointer(start: p.assumingMemoryBound(to: Float.self), count: n))
    }

    private func run(_ sql: String, _ bind: (OpaquePointer?) -> Void = { _ in }) {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        bind(stmt)
        sqlite3_step(stmt)
        sqlite3_finalize(stmt)
    }

    private func save(_ i: Identity) {
        identities[i.id] = i
        let json = String(decoding: (try? JSONEncoder().encode(i)) ?? Data(), as: UTF8.self)
        run("INSERT INTO identity(id, json) VALUES(?, ?) ON CONFLICT(id) DO UPDATE SET json=excluded.json") { s in
            sqlite3_bind_text(s, 1, i.id, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(s, 2, json, -1, SQLITE_TRANSIENT)
        }
    }

    private func addSample(_ id: String, _ e: [Float], chip: Data?, quality: Double, at: Date, visitId: String?, source: String) {
        e.withUnsafeBytes { raw in
            run("INSERT INTO sample(identity_id, embedding, chip, quality, at, visit_id, source) VALUES(?,?,?,?,?,?,?)") { s in
                sqlite3_bind_text(s, 1, id, -1, SQLITE_TRANSIENT)
                sqlite3_bind_blob(s, 2, raw.baseAddress, Int32(raw.count), SQLITE_TRANSIENT)
                if let chip { _ = chip.withUnsafeBytes { c in sqlite3_bind_blob(s, 3, c.baseAddress, Int32(c.count), SQLITE_TRANSIENT) } }
                else { sqlite3_bind_null(s, 3) }
                sqlite3_bind_double(s, 4, quality)
                sqlite3_bind_double(s, 5, at.timeIntervalSince1970)
                if let visitId { sqlite3_bind_text(s, 6, visitId, -1, SQLITE_TRANSIENT) } else { sqlite3_bind_null(s, 6) }
                sqlite3_bind_text(s, 7, source, -1, SQLITE_TRANSIENT)
            }
        }
        cache[id, default: []].append(e)
        pruneSamples(id)
    }

    private func pruneSamples(_ id: String) {
        guard let all = cache[id], all.count > config.maxExemplars else { return }
        var rowIds: [Int64] = []
        var stmt: OpaquePointer?
        sqlite3_prepare_v2(db, "SELECT id FROM sample WHERE identity_id=? ORDER BY id", -1, &stmt, nil)
        sqlite3_bind_text(stmt, 1, id, -1, SQLITE_TRANSIENT)
        while sqlite3_step(stmt) == SQLITE_ROW { rowIds.append(sqlite3_column_int64(stmt, 0)) }
        sqlite3_finalize(stmt)
        guard rowIds.count == all.count else { return }
        let keep = Set(IdentityMatcher.prune(all, max: config.maxExemplars))
        for (i, row) in rowIds.enumerated() where !keep.contains(i) {
            run("DELETE FROM sample WHERE id=?") { sqlite3_bind_int64($0, 1, row) }
        }
        cache[id] = all.indices.filter { keep.contains($0) }.map { all[$0] }
    }

    // MARK: Queries

    public func all() -> [Identity] {
        identities.values.sorted { ($0.lastSeen ?? $0.createdAt) > ($1.lastSeen ?? $1.createdAt) }
    }

    public func identity(_ id: String) -> Identity? { identities[id] }

    public func wasForgotten(_ id: String) -> Bool {
        var stmt: OpaquePointer?
        sqlite3_prepare_v2(db, "SELECT 1 FROM forgotten WHERE id=?", -1, &stmt, nil)
        sqlite3_bind_text(stmt, 1, id, -1, SQLITE_TRANSIENT)
        defer { sqlite3_finalize(stmt) }
        return sqlite3_step(stmt) == SQLITE_ROW
    }

    public func sampleCount(_ id: String) -> Int { cache[id]?.count ?? 0 }

    /// The most recent chip for an identity, for the 「人」 screen.
    public func chip(_ id: String) -> Data? {
        var stmt: OpaquePointer?
        sqlite3_prepare_v2(db, "SELECT chip FROM sample WHERE identity_id=? AND chip IS NOT NULL ORDER BY quality DESC, id DESC LIMIT 1", -1, &stmt, nil)
        sqlite3_bind_text(stmt, 1, id, -1, SQLITE_TRANSIENT)
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW, let p = sqlite3_column_blob(stmt, 0) else { return nil }
        return Data(bytes: p, count: Int(sqlite3_column_bytes(stmt, 0)))
    }

    public func sighting(visitId: String) -> (identityId: String?, decision: IdentityDecision)? {
        var stmt: OpaquePointer?
        sqlite3_prepare_v2(db, "SELECT identity_id, decision FROM sighting WHERE visit_id=?", -1, &stmt, nil)
        sqlite3_bind_text(stmt, 1, visitId, -1, SQLITE_TRANSIENT)
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        let id = sqlite3_column_text(stmt, 0).map { String(cString: $0) }
        let d = IdentityDecision(rawValue: String(cString: sqlite3_column_text(stmt, 1))) ?? .new
        return (id, d)
    }

    // MARK: Matching

    public func match(_ frames: [[Float]]) -> IdentityFact {
        let live = cache.filter { identities[$0.key] != nil }
        let r = IdentityMatcher.decide(frames: frames, gallery: live, kinds: identities.mapValues(\.kind), config: config)
        guard let id = r.identityId, let i = identities[id] else {
            return IdentityFact(identityId: nil, kind: nil, displayName: nil, decision: .new, score: r.score, frames: r.frames)
        }
        return IdentityFact(identityId: id, kind: i.kind, displayName: i.displayName, company: i.company, decision: r.decision,
                            score: r.score, frames: r.frames, lastSeen: i.lastSeen, priorVisits: i.visits)
    }

    // MARK: Learning

    /// Enroll a household member from portraits (the app's photo picker; in the sim, the indoor portraits).
    public func enrollHousehold(id: String, displayName: String, sightings: [FaceSighting], now: Date) {
        var i = identities[id] ?? Identity(id: id, kind: .household, displayName: displayName, company: nil, createdAt: now,
                                           lastSeen: nil, expiresAt: nil, visits: 0, days: [], pinned: true)
        i.displayName = displayName
        save(i)
        for s in sightings { addSample(id, s.embedding, chip: s.chipJPEG, quality: s.quality, at: now, visitId: nil, source: "portrait") }
    }

    /// After a visit ends: remember the face. Known strangers and couriers gain exemplars; a new face on a
    /// courier visit becomes 「{会社}の配達員A」; any other new face becomes a stranger that expires in 30 days.
    /// Household members gain door exemplars only when the owner confirms (design §6.4).
    @discardableResult
    public func conclude(visitId: String, fact: IdentityFact, sightings: [FaceSighting], role: VisitorRole,
                         company: String?, at: Date) -> Identity? {
        let usable = sightings.sorted { $0.quality > $1.quality }.prefix(3)
        guard !usable.isEmpty else { return nil }
        let day = Self.dayKey(at, calendar: calendar)
        var identity: Identity
        if let id = fact.identityId, var known = identities[id], fact.decision == .known {
            known.visits += 1
            known.lastSeen = at
            if known.days.first != day { known.days.insert(day, at: 0) }
            known.days = Array(known.days.prefix(30))
            if known.kind == .courier {
                if company != nil, known.company == nil { known.company = company }
                let days = known.kind == .courier && known.days.count >= 2 ? config.regularExpiryDays : config.courierExpiryDays
                known.expiresAt = at.addingTimeInterval(days * 86_400)
            } else if known.kind == .stranger, !known.pinned {
                known.expiresAt = at.addingTimeInterval(config.strangerExpiryDays * 86_400)
            }
            identity = known
            save(identity)
            if identity.kind != .household {
                for s in usable { addSample(identity.id, s.embedding, chip: s.chipJPEG, quality: s.quality, at: at, visitId: visitId, source: "door") }
            } else {
                stashPending(visitId: visitId, usable: Array(usable), at: at)
            }
        } else if let id = fact.identityId, var maybe = identities[id], fact.decision == .likely, maybe.kind == .stranger {
            // Probably the same person: link the visit, extend nothing, learn nothing.
            maybe.lastSeen = max(maybe.lastSeen ?? at, at)
            save(maybe)
            recordSighting(visitId: visitId, identityId: id, decision: .likely, score: fact.score, at: at)
            return maybe
        } else {
            if role == .household || fact.kind == .household {
                // Never learn a family face without the owner's say-so; keep the crops for 「この人は…」.
                stashPending(visitId: visitId, usable: Array(usable), at: at)
                recordSighting(visitId: visitId, identityId: fact.identityId, decision: fact.decision, score: fact.score, at: at)
                return nil
            }
            let courier = role == .courier || role == .postal
            let kind: IdentityKind = courier ? .courier : .stranger
            let id = "\(kind.rawValue)-\(UUID().uuidString.prefix(8).lowercased())"
            var name: String?
            if courier {
                let prefix = "\(company ?? "宅配")の配達員"
                let used = identities.values.compactMap(\.displayName).filter { $0.hasPrefix(prefix) }.count
                name = prefix + String(UnicodeScalar(UInt8(65 + min(used, 25))))
            }
            let expiry = courier ? config.courierExpiryDays : config.strangerExpiryDays
            identity = Identity(id: id, kind: kind, displayName: name, company: courier ? company : nil, createdAt: at, lastSeen: at,
                                expiresAt: at.addingTimeInterval(expiry * 86_400), visits: 1, days: [day], pinned: false)
            save(identity)
            for s in usable { addSample(id, s.embedding, chip: s.chipJPEG, quality: s.quality, at: at, visitId: visitId, source: "door") }
        }
        recordSighting(visitId: visitId, identityId: identity.id, decision: fact.decision, score: fact.score, at: at)
        return identity
    }

    private func stashPending(visitId: String, usable: [FaceSighting], at: Date) {
        for s in usable {
            s.embedding.withUnsafeBytes { raw in
                run("INSERT INTO pending(visit_id, embedding, chip, quality, at) VALUES(?,?,?,?,?)") { st in
                    sqlite3_bind_text(st, 1, visitId, -1, SQLITE_TRANSIENT)
                    sqlite3_bind_blob(st, 2, raw.baseAddress, Int32(raw.count), SQLITE_TRANSIENT)
                    if let chip = s.chipJPEG { _ = chip.withUnsafeBytes { c in sqlite3_bind_blob(st, 3, c.baseAddress, Int32(c.count), SQLITE_TRANSIENT) } }
                    else { sqlite3_bind_null(st, 3) }
                    sqlite3_bind_double(st, 4, s.quality)
                    sqlite3_bind_double(st, 5, at.timeIntervalSince1970)
                }
            }
        }
    }

    private func recordSighting(visitId: String, identityId: String?, decision: IdentityDecision, score: Double, at: Date) {
        run("INSERT OR REPLACE INTO sighting(visit_id, identity_id, decision, score, at) VALUES(?,?,?,?,?)") { s in
            sqlite3_bind_text(s, 1, visitId, -1, SQLITE_TRANSIENT)
            if let identityId { sqlite3_bind_text(s, 2, identityId, -1, SQLITE_TRANSIENT) } else { sqlite3_bind_null(s, 2) }
            sqlite3_bind_text(s, 3, decision.rawValue, -1, SQLITE_TRANSIENT)
            sqlite3_bind_double(s, 4, score)
            sqlite3_bind_double(s, 5, at.timeIntervalSince1970)
        }
    }

    /// The owner says who was at the door on a visit (「この人は 母」): that visit's face crops move to
    /// the chosen identity. This is how household members gain door-camera exemplars.
    @discardableResult
    public func confirm(visitId: String, as identityId: String, at: Date) -> Bool {
        guard var target = identities[identityId] else { return false }
        var moved = 0
        // Crops held back for owner confirmation.
        var stmt: OpaquePointer?
        sqlite3_prepare_v2(db, "SELECT embedding, chip, quality, at FROM pending WHERE visit_id=?", -1, &stmt, nil)
        sqlite3_bind_text(stmt, 1, visitId, -1, SQLITE_TRANSIENT)
        var rows: [([Float], Data?, Double)] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let e = Self.blobFloats(stmt, 0)
            let chip = sqlite3_column_blob(stmt, 1).map { Data(bytes: $0, count: Int(sqlite3_column_bytes(stmt, 1))) }
            rows.append((e, chip, sqlite3_column_double(stmt, 2)))
        }
        sqlite3_finalize(stmt)
        for r in rows { addSample(identityId, r.0, chip: r.1, quality: r.2, at: at, visitId: visitId, source: "owner") }
        moved += rows.count
        run("DELETE FROM pending WHERE visit_id=?") { sqlite3_bind_text($0, 1, visitId, -1, SQLITE_TRANSIENT) }
        // Or crops already filed under another (wrong) identity.
        if let previous = sighting(visitId: visitId)?.identityId, previous != identityId {
            run("UPDATE sample SET identity_id=?, source='owner' WHERE visit_id=? AND identity_id=?") { s in
                sqlite3_bind_text(s, 1, identityId, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(s, 2, visitId, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(s, 3, previous, -1, SQLITE_TRANSIENT)
            }
            let (_, samples) = Self.loadAll(db)
            cache = samples
            moved += 1
            if (cache[previous] ?? []).isEmpty { forget(previous) }
        }
        guard moved > 0 else { return false }
        target.visits += 1
        target.lastSeen = max(target.lastSeen ?? at, at)
        save(target)
        recordSighting(visitId: visitId, identityId: identityId, decision: .known, score: 1, at: at)
        return true
    }

    // MARK: Owner edits (「人」 screen)

    /// Rename, pin, set the company or the kind. Returns the updated identity.
    @discardableResult
    public func edit(_ id: String, displayName: String?, company: String?, pinned: Bool?, kind: IdentityKind?) -> Identity? {
        guard var i = identities[id] else { return nil }
        if let displayName { i.displayName = displayName }
        if let company { i.company = company.isEmpty ? nil : company }
        if let kind { i.kind = kind }
        if let pinned { i.pinned = pinned }
        // Family and pinned faces never expire.
        if i.kind == .household || i.pinned { i.expiresAt = nil }
        save(i)
        return i
    }

    /// Two entries are the same face: `other`'s samples and sightings move to `keep`, then `other` goes.
    @discardableResult
    public func merge(keep: String, other: String) -> Identity? {
        guard keep != other, var k = identities[keep], let o = identities[other] else { return nil }
        run("UPDATE sample SET identity_id=? WHERE identity_id=?") { s in
            sqlite3_bind_text(s, 1, keep, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(s, 2, other, -1, SQLITE_TRANSIENT)
        }
        run("UPDATE sighting SET identity_id=? WHERE identity_id=?") { s in
            sqlite3_bind_text(s, 1, keep, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(s, 2, other, -1, SQLITE_TRANSIENT)
        }
        k.visits += o.visits
        k.lastSeen = [k.lastSeen, o.lastSeen].compactMap { $0 }.max()
        k.days = Array(Set(k.days + o.days)).sorted(by: >).prefix(30).map { $0 }
        if k.company == nil { k.company = o.company }
        if k.displayName == nil { k.displayName = o.displayName }
        if o.pinned { k.pinned = true }
        if let e = o.expiresAt, let ke = k.expiresAt { k.expiresAt = max(e, ke) }
        identities[other] = nil
        run("DELETE FROM identity WHERE id=?") { sqlite3_bind_text($0, 1, other, -1, SQLITE_TRANSIENT) }
        save(k)
        let (_, samples) = Self.loadAll(db)
        cache = samples
        pruneSamples(keep)
        return k
    }

    /// Learn from photos the owner picked: into `id`, or a new household member when `id` is nil.
    @discardableResult
    public func enrollPhotos(id: String?, displayName: String, sightings: [FaceSighting], now: Date) -> Identity? {
        guard !sightings.isEmpty else { return nil }
        let target = id ?? "household-" + UUID().uuidString.prefix(8).lowercased()
        if identities[target] == nil {
            save(Identity(id: target, kind: .household, displayName: displayName, company: nil, createdAt: now,
                          lastSeen: nil, expiresAt: nil, visits: 0, days: [], pinned: true))
        }
        for s in sightings { addSample(target, s.embedding, chip: s.chipJPEG, quality: s.quality, at: now, visitId: nil, source: "photo") }
        return identities[target]
    }

    /// 「この人ではない」: the face on this visit was matched to the wrong person. Its crops leave that person and
    /// the sighting forgets the match. Returns the identity that was wrongly matched.
    @discardableResult
    public func reject(visitId: String) -> String? {
        guard let previous = sighting(visitId: visitId)?.identityId else { return nil }
        run("DELETE FROM sample WHERE visit_id=? AND identity_id=?") { s in
            sqlite3_bind_text(s, 1, visitId, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(s, 2, previous, -1, SQLITE_TRANSIENT)
        }
        run("UPDATE sighting SET identity_id=NULL, decision='new' WHERE visit_id=?") { sqlite3_bind_text($0, 1, visitId, -1, SQLITE_TRANSIENT) }
        if var i = identities[previous] {
            i.visits = max(0, i.visits - 1)
            save(i)
        }
        let (_, samples) = Self.loadAll(db)
        cache = samples
        return previous
    }

    /// 「この人を忘れる」: the identity, its samples and sightings go; the visits stay.
    public func forget(_ id: String) {
        identities[id] = nil
        cache[id] = nil
        // Crops held back for confirmation on this person's visits go too, and a configured household
        // member is not enrolled again from portraits at the next start.
        run("DELETE FROM pending WHERE visit_id IN (SELECT visit_id FROM sighting WHERE identity_id=?)") {
            sqlite3_bind_text($0, 1, id, -1, SQLITE_TRANSIENT)
        }
        run("INSERT OR REPLACE INTO forgotten(id, at) VALUES(?, ?)") {
            sqlite3_bind_text($0, 1, id, -1, SQLITE_TRANSIENT)
            sqlite3_bind_double($0, 2, Date().timeIntervalSince1970)
        }
        run("DELETE FROM identity WHERE id=?") { sqlite3_bind_text($0, 1, id, -1, SQLITE_TRANSIENT) }
        run("DELETE FROM sample WHERE identity_id=?") { sqlite3_bind_text($0, 1, id, -1, SQLITE_TRANSIENT) }
        run("UPDATE sighting SET identity_id=NULL WHERE identity_id=?") { sqlite3_bind_text($0, 1, id, -1, SQLITE_TRANSIENT) }
    }

    /// Nightly: expired couriers and strangers go; pending crops older than 30 days go.
    public func purge(now: Date) -> Int {
        let expired = identities.values.filter { !$0.pinned && ($0.expiresAt.map { $0 < now } ?? false) }
        for i in expired { forget(i.id) }
        run("DELETE FROM pending WHERE at < ?") { sqlite3_bind_double($0, 1, now.addingTimeInterval(-30 * 86_400).timeIntervalSince1970) }
        return expired.count
    }

    static func dayKey(_ d: Date, calendar: Calendar) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: d)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }
}
