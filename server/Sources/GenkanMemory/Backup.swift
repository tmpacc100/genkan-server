import Foundation
import SQLite3

/// Nightly copies of the databases (visits, rules, faces). The home server is the only place this data
/// lives; the copies land in `<var>/backup/`, where the Mac's own backup (Time Machine) picks them up.
public enum DatabaseBackup {
    public enum Failure: Error { case open(String), copy(String) }

    /// A consistent copy of a live database (safe with WAL and concurrent writers, via `VACUUM INTO`),
    /// named `<name>-<stamp>.sqlite`. Keeps the newest `keep` copies of that name.
    @discardableResult
    public static func snapshot(_ source: URL, into dir: URL, stamp: String, keep: Int = 7) throws -> URL {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        let name = source.deletingPathExtension().lastPathComponent
        let target = dir.appending(path: "\(name)-\(stamp).sqlite")
        try? FileManager.default.removeItem(at: target)
        var db: OpaquePointer?
        guard sqlite3_open_v2(source.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            defer { sqlite3_close(db) }
            throw Failure.open(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 5000)
        let quoted = target.path.replacingOccurrences(of: "'", with: "''")
        var err: UnsafeMutablePointer<CChar>?
        guard sqlite3_exec(db, "VACUUM INTO '\(quoted)'", nil, nil, &err) == SQLITE_OK else {
            let msg = err.map { String(cString: $0) } ?? "vacuum"
            sqlite3_free(err)
            throw Failure.copy(msg)
        }
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
        prune(dir, name: name, keep: keep)
        return target
    }

    /// The newest copy's modification date, if any.
    public static func newest(in dir: URL) -> Date? {
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        return files.compactMap { try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate }.max()
    }

    static func prune(_ dir: URL, name: String, keep: Int) {
        let files = ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [])
            .filter { $0.hasPrefix("\(name)-") && $0.hasSuffix(".sqlite") }
            .sorted()   // stamps are yyyyMMdd, so lexical order is date order
        for f in files.dropLast(keep) { try? FileManager.default.removeItem(at: dir.appending(path: f)) }
    }
}
