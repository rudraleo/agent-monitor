import Foundation
import GRDB

extension Store {
    /// Sessions that did nothing since a date. Pinned ones and those in `keep` stay.
    private static func old(before date: Date, keep: Set<String>, _ db: Database) throws -> [String] {
        try String.fetchAll(
            db,
            sql: """
                SELECT s.id FROM sessions s WHERE MAX(s.last, COALESCE((SELECT MAX(a.last) FROM agents a WHERE a.session = s.id), 0)) < ?
                  AND NOT EXISTS(SELECT 1 FROM marks m WHERE m.session = s.id AND m.pinned)
                """, arguments: [date.timeIntervalSince1970]
        ).filter { !keep.contains($0) }
    }

    public func countHistory(before date: Date, keep: Set<String> = []) throws -> (sessions: Int, cost: Double) {
        try pool.read { db in
            let ids = Set(try Self.old(before: date, keep: keep, db))
            let costs = try Row.fetchAll(db, sql: "SELECT session, SUM(cost) c FROM usage GROUP BY session")
            return (ids.count, costs.reduce(0) { $0 + (ids.contains($1["session"]) ? $1["c"] ?? 0 : 0) })
        }
    }

    /// Forgets whole sessions, with their saved text, cost and alerts. The agents' own files are not touched, and what
    /// was deleted is remembered by its ids only, so reading those files again does not bring it back.
    public func deleteHistory(before date: Date, keep: Set<String> = []) throws {
        archiveLock.lock()
        defer { archiveLock.unlock() }
        let deleted = try pool.write { db in
            let ids = try Self.old(before: date, keep: keep, db)
            for id in ids { try delete(session: id, db) }
            return !ids.isEmpty
        }
        guard deleted else { return }
        // Gives the space back. Without the checkpoint, the text would stay in the file beside the history.
        try pool.vacuum()
        try pool.writeWithoutTransaction { _ = try $0.checkpoint(.truncate) }
        try archive.shrink()
    }

    private func delete(session: String, _ db: Database) throws {
        let moved = try handOver(session, db)
        try archive.move(moved)
        let events = try Int64.fetchAll(db, sql: "SELECT id FROM events WHERE session = ?", arguments: [session])
        try archive.remove(events: events)
        try db.execute(
            sql: """
                INSERT INTO deleted SELECT ?1, MAX(s.last, COALESCE((SELECT MAX(last) FROM agents WHERE session = ?1), 0),
                    COALESCE((SELECT MAX(ts) FROM events WHERE session = ?1), 0), COALESCE((SELECT MAX(ts) FROM usage WHERE session = ?1), 0))
                  FROM sessions s WHERE s.id = ?1
                  ON CONFLICT DO UPDATE SET until = MAX(until, excluded.until);
                """, arguments: [session])
        try db.execute(
            sql: "INSERT OR IGNORE INTO gone SELECT client || ':' || msg_id FROM usage WHERE session = ?1 AND agent != '\(Unlogged.agent)'",
            arguments: [session])
        try db.execute(
            sql: "INSERT OR IGNORE INTO gone SELECT call_id FROM events WHERE session = ? AND kind = 'tool' AND length(call_id) >= 16",
            arguments: [session])
        for (table, column) in [
            ("events", "session"), ("usage", "session"), ("agents", "session"), ("billing", "session"), ("totals", "session"),
            ("pulls", "session"),
            ("marks", "session"), ("alerts", "session"), ("samples", "key"), ("sessions", "id"),
        ] { try db.execute(sql: "DELETE FROM \(table) WHERE \(column) = ?", arguments: [session]) }
    }

    /// A fork reads what it copied from the session it was copied from. Its first copy takes over what the original has.
    private func handOver(_ session: String, _ db: Database) throws -> [(from: Int64, to: Int64, ts: Double)] {
        let rows = try Row.fetchAll(
            db,
            sql: """
                SELECT e.id, COALESCE(
                  (SELECT MIN(c.id) FROM events c WHERE e.kind = 'tool' AND length(e.call_id) >= 16 AND c.kind = 'tool' AND c.call_id = e.call_id
                     AND c.tool = e.tool AND c.copied = 1 AND c.session != e.session),
                  (SELECT MIN(c.id) FROM events c WHERE c.ts = e.ts AND c.kind = e.kind AND c.call_id IS e.call_id AND c.copied = 1 AND c.session != e.session)) heir
                FROM events e WHERE e.session = ? AND e.copied = 0 AND heir IS NOT NULL
                """, arguments: [session])
        return try rows.map { r in
            let heir: Int64 = r["heir"]
            try db.execute(sql: "UPDATE events SET copied = 0 WHERE id = ?", arguments: [heir])
            // Its own total still covers what was deleted.
            try db.execute(sql: "INSERT OR IGNORE INTO deleted SELECT session, 0 FROM events WHERE id = ?", arguments: [heir])
            return (r["id"], heir, try Double.fetchOne(db, sql: "SELECT ts FROM events WHERE id = ?", arguments: [heir]) ?? 0)
        }
    }

    public var historyBytes: Int64 {
        ["", "-wal"].reduce(0) { $0 + (((try? FileManager.default.attributesOfItem(atPath: pool.path + $1)[.size]) as? Int64) ?? 0) }
    }
}
