import Foundation
import GRDB

/// Full text of events whose preview had to be shortened, compressed, so a conversation
/// stays readable after the agent deletes its own file. A separate database, so removing
/// the copies gives the space back and leaves the history alone.
public final class Archive: @unchecked Sendable {
    private let url: URL
    private let queue: DatabaseQueue
    private var hidden = false, lastHidden: Int64 = 0

    init(url: URL, readonly: Bool = false) throws {
        self.url = url
        var config = Configuration()
        config.readonly = readonly
        config.busyMode = .timeout(5)
        queue = try DatabaseQueue(path: url.path, configuration: config)
        if readonly { return }
        try queue.write {
            // `ts` guards against an event id being used again for something else.
            try $0.execute(sql: "CREATE TABLE IF NOT EXISTS bodies(event INTEGER PRIMARY KEY, ts REAL NOT NULL, input BLOB, output BLOB)")
            // The words of each body, for searching. It is kept here so it goes when the copies do.
            try $0.execute(sql: "CREATE VIRTUAL TABLE IF NOT EXISTS words USING fts5(input, output, content='', contentless_delete=1, tokenize='unicode61')")
            // Whatever is saved from now on has its secrets hidden already.
            if try Int.fetchOne($0, sql: "SELECT EXISTS(SELECT 1 FROM bodies)") == 0 { try $0.execute(sql: "PRAGMA user_version = 1") }
        }
    }

    public var bytes: Int64 {
        ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.int64Value ?? 0
    }

    struct Body {
        var event: Int64, ts: Double
        var input: String?, output: String?
    }

    func save(_ bodies: [Body]) throws {
        try queue.write { db in
            for var b in bodies {
                (b.input, b.output) = (b.input.map(Redact.text), b.output.map(Redact.text))
                try db.execute(
                    sql: "INSERT OR REPLACE INTO bodies VALUES (?,?,?,?)",
                    arguments: [b.event, b.ts, try b.input.map(Self.pack), try b.output.map(Self.pack)])
                try Self.index(b.event, b.input, b.output, db)
            }
        }
    }

    private static func index(_ event: Int64, _ input: String?, _ output: String?, _ db: Database) throws {
        try db.execute(sql: "INSERT OR REPLACE INTO words(rowid, input, output) VALUES (?,?,?)", arguments: [event, input, output])
    }

    /// Hides secrets in copies saved before that was done. Returns how many it looked at; none once all are done.
    func hideSecrets(limit: Int) throws -> Int {
        guard !hidden else { return 0 }
        return try queue.write { db in
            hidden = try Int.fetchOne(db, sql: "PRAGMA user_version") ?? 0 >= 1
            guard !hidden else { return 0 }
            let rows = try Row.fetchAll(db, sql: "SELECT event, input, output FROM bodies WHERE event > ? ORDER BY event LIMIT ?", arguments: [lastHidden, limit])
            for r in rows {
                try autoreleasepool {
                    let old = (Self.unpack(r["input"]), Self.unpack(r["output"])), new = (old.0.map(Redact.text), old.1.map(Redact.text)), id: Int64 = r["event"]
                    guard old.0 != new.0 || old.1 != new.1 else { return }
                    try db.execute(sql: "UPDATE bodies SET input = ?, output = ? WHERE event = ?", arguments: [try new.0.map(Self.pack), try new.1.map(Self.pack), id])
                    try Self.index(id, new.0, new.1, db)
                }
            }
            if let end = rows.last { lastHidden = end["event"] } else { try db.execute(sql: "PRAGMA user_version = 1"); hidden = true }
            return rows.count
        }
    }

    /// Adds copies saved before searching existed. Returns how many it added.
    func indexMissing(limit: Int) throws -> Int {
        try queue.write { db in
            let rows = try Row.fetchAll(db, sql: "SELECT event, input, output FROM bodies WHERE event NOT IN (SELECT rowid FROM words) ORDER BY event LIMIT ?", arguments: [limit])
            for r in rows {
                try autoreleasepool { try Self.index(r["event"], Self.unpack(r["input"]), Self.unpack(r["output"]), db) }
            }
            return rows.count
        }
    }

    /// The newest events whose full text has these words in this order; the last may be unfinished.
    func find(_ text: String, limit: Int = 5000) -> [(event: Int64, ts: Double)] {
        // In quotes, nothing typed is taken for a search operator.
        let phrase = "\"" + text.replacingOccurrences(of: "\0", with: " ").replacingOccurrences(of: "\"", with: "\"\"") + "\"*"
        return (try? queue.read { db in
            try Row.fetchAll(db, sql: "SELECT b.event, b.ts FROM words w JOIN bodies b ON b.event = w.rowid WHERE words MATCH ? ORDER BY w.rowid DESC LIMIT ?", arguments: [phrase, limit])
                .map { ($0["event"], $0["ts"]) }
        }) ?? []
    }

    func body(event: Int64, ts: Double) -> Body? {
        try? queue.read { db in
            try Row.fetchOne(db, sql: "SELECT input, output FROM bodies WHERE event = ? AND ts = ?", arguments: [event, ts]).map {
                Body(event: event, ts: ts, input: Self.unpack($0["input"]), output: Self.unpack($0["output"]))
            }
        }
    }

    func remove(events: [Int64]) throws {
        try queue.write { db in
            for e in events {
                try db.execute(sql: "DELETE FROM bodies WHERE event = ?", arguments: [e])
                try db.execute(sql: "DELETE FROM words WHERE rowid = ?", arguments: [e])
            }
        }
    }

    func removeAll() throws {
        try queue.write {
            try $0.execute(sql: "DELETE FROM bodies")
            try $0.execute(sql: "INSERT INTO words(words) VALUES('delete-all')")
        }
        try queue.vacuum()
    }

    /// For tests: as if the copies were saved before searching existed.
    func forgetSecrets() throws { try queue.write { try $0.execute(sql: "PRAGMA user_version = 0") }; (hidden, lastHidden) = (false, 0) }
    func forgetWords() throws { try queue.write { try $0.execute(sql: "INSERT INTO words(words) VALUES('delete-all')") } }

    private static func pack(_ s: String) throws -> Data {
        try (Data(s.utf8) as NSData).compressed(using: .lzfse) as Data
    }
    private static func unpack(_ d: Data?) -> String? {
        guard let d, let raw = try? (d as NSData).decompressed(using: .lzfse) else { return nil }
        return String(decoding: raw as Data, as: UTF8.self)
    }
}

extension Store {
    public func setSavesFullText(_ on: Bool) {
        archiveLock.withLock { savesFullText = on }
    }

    /// Copies the full text of up to `limit` events that have not been looked at yet, oldest
    /// first as agents delete those first. Returns how many it looked at.
    @discardableResult
    public func saveFullText(limit: Int = 400) throws -> Int {
        archiveLock.lock()
        defer { archiveLock.unlock() }
        guard savesFullText else { return 0 }
        let rows = try pool.read {
            try Row.fetchAll($0, sql: """
                SELECT e.*, '' AS stitle, 'claudeCode' AS client,
                  e.copied AND EXISTS(SELECT 1 FROM events o WHERE \(Self.sameEvent) AND o.copied = 0) AS shared
                FROM events e WHERE e.kept = 0 ORDER BY e.id LIMIT ?
                """, arguments: [limit]).map { (row: Self.event($0), shared: $0["shared"] as Bool) }
        }
        guard !rows.isEmpty else {
            let n = try archive.hideSecrets(limit: limit)
            return n > 0 ? n : try archive.indexMissing(limit: limit)
        }
        // A fork's copied rows are read from the original's saved text.
        let bodies: [Archive.Body] = rows.compactMap { r in
            let e = r.row
            let long = (input: Writer.isClipped(e.preview), output: Writer.isClipped(e.result))
            guard !r.shared, long.input || long.output else { return nil }
            return autoreleasepool {
                let full = EventDetail.load(e)
                let input = long.input && full.input != e.preview ? full.input : nil
                let output = long.output && full.output != e.result ? full.output : nil
                guard input != nil || output != nil else { return nil }
                return Archive.Body(event: e.id, ts: e.ts.timeIntervalSince1970, input: input, output: output)
            }
        }
        if !bodies.isEmpty { try archive.save(bodies) }
        try pool.write { db in
            for r in rows { try db.execute(sql: "UPDATE events SET kept = 1 WHERE id = ?", arguments: [r.row.id]) }
        }
        return rows.count
    }

    /// Saves text that was come across while reading.
    func keep(_ bodies: [Archive.Body]) throws {
        archiveLock.lock()
        defer { archiveLock.unlock() }
        guard savesFullText else { return }
        // A call's result can come long after its arguments, which are then already saved.
        try archive.save(bodies.map { b in
            guard b.input == nil || b.output == nil, let old = archive.body(event: b.event, ts: b.ts) else { return b }
            return Archive.Body(event: b.event, ts: b.ts, input: b.input ?? old.input, output: b.output ?? old.output)
        })
    }

    /// Whether `o` is `e` or the row a fork copied it from.
    private static let sameEvent = "o.ts = e.ts AND o.kind = e.kind AND o.call_id IS e.call_id AND o.preview = e.preview AND o.result = e.result"

    /// Finds text in the saved full copies, as a table `hit` of events: the ones it was saved for and their copies in forks.
    func fullTextHits(_ text: String) -> (sql: String, argument: String)? {
        let found = archive.find(text)
        guard !found.isEmpty, let json = try? JSONSerialization.data(withJSONObject: found.map { [$0.event, $0.ts] as [Any] }) else { return nil }
        let sql = """
            WITH found AS MATERIALIZED (
              SELECT o.* FROM json_each(?) j JOIN events o ON o.id = json_extract(j.value, '$[0]') AND abs(o.ts - json_extract(j.value, '$[1]')) < 0.001),
            hit AS MATERIALIZED (
              SELECT id FROM found UNION SELECT e.id FROM found o JOIN events e ON e.copied = 1 AND \(Self.sameEvent))
            """
        return (sql, String(decoding: json, as: UTF8.self))
    }

    /// The part of the full text around what was searched for.
    func excerpt(_ e: EventRow, around text: String) -> String? {
        let d = detail(e)
        for t in [d.input, d.output] {
            guard let r = t.range(of: text, options: [.caseInsensitive, .diacriticInsensitive]) else { continue }
            let from = t.index(r.lowerBound, offsetBy: -80, limitedBy: t.startIndex) ?? t.startIndex
            let to = t.index(r.upperBound, offsetBy: 160, limitedBy: t.endIndex) ?? t.endIndex
            return (from > t.startIndex ? "…" : "") + Parse.oneLine(String(t[from..<to])) + (to < t.endIndex ? "…" : "")
        }
        return nil
    }

    /// The full record: from the agent's file while it exists, then from the saved copy.
    public func detail(_ e: EventRow) -> EventDetail {
        var d = EventDetail.load(e)
        guard !d.isComplete else { return d }
        let original = try? pool.read {
            try Row.fetchOne($0, sql: """
                SELECT o.id, o.ts FROM events e JOIN events o ON \(Self.sameEvent)
                WHERE e.id = ? AND (o.copied = 0 OR o.id = e.id) ORDER BY o.copied, o.id != e.id LIMIT 1
                """, arguments: [e.id])
        }
        let saved = original.flatMap { archive.body(event: $0["id"], ts: $0["ts"]) }
        if let t = saved?.input { d.input = t } else if e.kind == .tool { d.input = EventDetail.readable(e.preview) }
        if let t = saved?.output { d.output = t }
        d.isComplete = (saved?.input != nil || !Writer.isClipped(e.preview)) && (saved?.output != nil || !Writer.isClipped(e.result))
        return d
    }

    /// Removes every saved copy and stops saving more. Agents' own files and the previews stay.
    public func deleteFullText() throws {
        // Waits for a save already under way, so nothing is written back afterwards.
        archiveLock.lock()
        defer { archiveLock.unlock() }
        savesFullText = false
        try archive.removeAll()
        try pool.write { try $0.execute(sql: "UPDATE events SET kept = 0") }
    }
}
