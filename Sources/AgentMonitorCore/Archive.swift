import CryptoKit
import Foundation
import GRDB

/// Full text of events whose preview had to be shortened, compressed, so a conversation
/// stays readable after the agent deletes its own file. A separate database, so removing
/// the copies gives the space back and leaves the history alone.
public final class Archive: @unchecked Sendable {
    private let url: URL
    private let queue: DatabaseQueue
    private var hidden = false, lastHidden: Int64 = 0
    private var indexed = false
    /// Set only through `unlock` and `encrypt`, inside the queue, so it always fits what is saved.
    private var key: SymmetricKey?
    private static let mark = Data("AGM1".utf8), known = Data("Agent Monitor".utf8)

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
            try $0.execute(
                sql:
                    "CREATE VIRTUAL TABLE IF NOT EXISTS words USING fts5(input, output, content='', contentless_delete=1, tokenize='unicode61')"
            )
            // One row while the copies are encrypted, to tell the right key from a wrong one.
            try $0.execute(sql: "CREATE TABLE IF NOT EXISTS lock(id INTEGER PRIMARY KEY CHECK (id = 1), sample BLOB NOT NULL)")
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

    // MARK: Encryption

    private static func sample(_ db: Database) throws -> Data? {
        guard try db.tableExists("lock") else { return nil }
        return try Data.fetchOne(db, sql: "SELECT sample FROM lock")
    }
    public var isEncrypted: Bool { ((try? queue.read(Self.sample)) ?? nil) != nil }
    /// Encrypted, and the key was not given. Nothing can be read or saved.
    public var isLocked: Bool { (try? queue.read { try key == nil && Self.sample($0) != nil }) ?? true }

    /// Returns false if this is not the key the copies were encrypted with.
    @discardableResult func unlock(_ k: SymmetricKey) throws -> Bool {
        try queue.write { db in
            guard let s = try Self.sample(db) else { return true }
            guard let box = try? AES.GCM.SealedBox(combined: s), (try? AES.GCM.open(box, using: k)) == Self.known else { return false }
            key = k
            return true
        }
    }

    /// Encrypts every copy with this key, or with nil makes them plain again. All of them change, or none.
    /// The word index would give the text away, so there is none while the copies are encrypted.
    func encrypt(_ new: SymmetricKey?) throws {
        guard !isLocked else { throw ToolError("The saved conversations are locked: their key is not in this Mac's Keychain.") }
        let old = key
        do {
            try queue.write { db in
                try db.execute(sql: "INSERT INTO words(words) VALUES('delete-all')")
                var last: Int64 = 0
                while let end = try autoreleasepool(invoking: { () -> Int64? in
                    let rows = try Row.fetchAll(
                        db, sql: "SELECT event, input, output FROM bodies WHERE event > ? ORDER BY event LIMIT 200", arguments: [last])
                    for r in rows {
                        let packed: [Data?] = [r["input"], r["output"]]
                        key = old
                        let text = packed.map(unpack)
                        guard zip(packed, text).allSatisfy({ ($0 == nil) == ($1 == nil) }) else {
                            throw ToolError("A saved conversation could not be read, so nothing was changed.")
                        }
                        key = new
                        try db.execute(
                            sql: "UPDATE bodies SET input = ?, output = ? WHERE event = ?",
                            arguments: [try text[0].map { try pack($0) }, try text[1].map { try pack($0) }, r["event"] as Int64])
                        if new == nil { try Self.index(r["event"], text[0], text[1], db) }
                    }
                    return rows.last?["event"]
                }) { last = end }
                try db.execute(sql: "DELETE FROM lock")
                if let new {
                    try db.execute(sql: "INSERT INTO lock VALUES (1, ?)", arguments: [try AES.GCM.seal(Self.known, using: new).combined!])
                }
                key = new
            }
        } catch {
            try? queue.write { _ in key = old }
            throw error
        }
        // Takes the plain text out of the pages that are no longer used.
        try queue.vacuum()
    }

    func save(_ bodies: [Body]) throws {
        try queue.write { db in
            guard try key != nil || Self.sample(db) == nil else { throw ToolError("The saved conversations are locked.") }
            for var b in bodies {
                (b.input, b.output) = (b.input.map(Redact.text), b.output.map(Redact.text))
                try db.execute(
                    sql: "INSERT OR REPLACE INTO bodies VALUES (?,?,?,?)",
                    arguments: [b.event, b.ts, try b.input.map { try pack($0) }, try b.output.map { try pack($0) }])
                if key == nil { try Self.index(b.event, b.input, b.output, db) }
            }
        }
    }

    private static func index(_ event: Int64, _ input: String?, _ output: String?, _ db: Database) throws {
        try db.execute(sql: "INSERT OR REPLACE INTO words(rowid, input, output) VALUES (?,?,?)", arguments: [event, input, output])
    }

    /// Hides secrets in copies saved before that was done. Returns how many it looked at; none once all are done.
    func hideSecrets(limit: Int) throws -> Int {
        guard !hidden, !isLocked else { return 0 }
        return try queue.write { db in
            hidden = try Int.fetchOne(db, sql: "PRAGMA user_version") ?? 0 >= 1
            guard !hidden else { return 0 }
            let rows = try Row.fetchAll(
                db, sql: "SELECT event, input, output FROM bodies WHERE event > ? ORDER BY event LIMIT ?", arguments: [lastHidden, limit])
            for r in rows {
                try autoreleasepool {
                    let old = (unpack(r["input"]), unpack(r["output"]))
                    let new = (old.0.map(Redact.text), old.1.map(Redact.text))
                    let id: Int64 = r["event"]
                    guard old.0 != new.0 || old.1 != new.1 else { return }
                    try db.execute(
                        sql: "UPDATE bodies SET input = ?, output = ? WHERE event = ?",
                        arguments: [try new.0.map { try pack($0) }, try new.1.map { try pack($0) }, id])
                    if key == nil { try Self.index(id, new.0, new.1, db) }
                }
            }
            if let end = rows.last {
                lastHidden = end["event"]
            } else {
                try db.execute(sql: "PRAGMA user_version = 1")
                hidden = true
            }
            return rows.count
        }
    }

    /// Adds copies saved before searching existed. Returns how many it added.
    func indexMissing(limit: Int) throws -> Int {
        try queue.write { db in
            guard !indexed, try Self.sample(db) == nil else { return 0 }
            let rows = try Row.fetchAll(
                db, sql: "SELECT event, input, output FROM bodies WHERE event NOT IN (SELECT rowid FROM words) ORDER BY event LIMIT ?",
                arguments: [limit])
            // New copies are added as they are saved, so this has to be looked through once only.
            indexed = rows.isEmpty
            for r in rows {
                try autoreleasepool { try Self.index(r["event"], unpack(r["input"]), unpack(r["output"]), db) }
            }
            return rows.count
        }
    }

    /// The newest events whose full text has these words in this order; the last may be unfinished.
    func find(_ text: String, limit: Int = 5000) -> [(event: Int64, ts: Double)] {
        if isEncrypted { return scan(text, limit: limit) }
        // In quotes, nothing typed is taken for a search operator.
        let phrase = "\"" + text.replacingOccurrences(of: "\0", with: " ").replacingOccurrences(of: "\"", with: "\"\"") + "\"*"
        return
            (try? queue.read { db in
                try Row.fetchAll(
                    db,
                    sql:
                        "SELECT b.event, b.ts FROM words w JOIN bodies b ON b.event = w.rowid WHERE words MATCH ? ORDER BY w.rowid DESC LIMIT ?",
                    arguments: [phrase, limit]
                )
                .map { ($0["event"], $0["ts"]) }
            }) ?? []
    }

    /// Reads every copy, newest first. Slower than the index, which encrypted copies can't have.
    private func scan(_ text: String, limit: Int) -> [(event: Int64, ts: Double)] {
        (try? queue.read { db in
            guard key != nil, !text.isEmpty else { return [] }
            var found: [(event: Int64, ts: Double)] = []
            let rows = try Row.fetchCursor(db, sql: "SELECT event, ts, input, output FROM bodies ORDER BY event DESC")
            while found.count < limit, let r = try rows.next() {
                autoreleasepool {
                    for d in [r["input"], r["output"]] as [Data?]
                    where unpack(d)?.range(of: text, options: [.caseInsensitive, .diacriticInsensitive]) != nil {
                        found.append((r["event"], r["ts"]))
                        break
                    }
                }
            }
            return found
        }) ?? []
    }

    func body(event: Int64, ts: Double) -> Body? {
        try? queue.read { db in
            try Row.fetchOne(db, sql: "SELECT input, output FROM bodies WHERE event = ? AND ts = ?", arguments: [event, ts]).map {
                Body(event: event, ts: ts, input: unpack($0["input"]), output: unpack($0["output"]))
            }
        }
    }

    /// Keeps copies whose events were stored again under other ids. Works without the key.
    func move(_ events: [(from: Int64, to: Int64, ts: Double)]) throws {
        indexed = false
        try queue.write { db in
            for e in events { try db.execute(sql: "DELETE FROM words WHERE rowid = ?", arguments: [e.from]) }
            // By way of negative ids, as an old id may be another's new one.
            for e in events {
                try db.execute(sql: "UPDATE bodies SET event = ?, ts = ? WHERE event = ?", arguments: [-e.to, e.ts, e.from])
            }
            try db.execute(sql: "DELETE FROM bodies WHERE -event IN (SELECT event FROM bodies WHERE event < 0)")
            try db.execute(sql: "UPDATE bodies SET event = -event WHERE event < 0")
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

    /// Gives the space of what was removed back.
    func shrink() throws { try queue.vacuum() }

    func removeAll() throws {
        try queue.write {
            try $0.execute(sql: "DELETE FROM bodies")
            // With the key lost, this is the way to start again.
            if key == nil { try $0.execute(sql: "DELETE FROM lock") }
            try $0.execute(sql: "INSERT INTO words(words) VALUES('delete-all')")
        }
        try queue.vacuum()
    }

    /// For tests: as if the copies were saved before searching existed.
    func forgetSecrets() throws {
        try queue.write { try $0.execute(sql: "PRAGMA user_version = 0") }
        (hidden, lastHidden) = (false, 0)
    }
    func spoil(event: Int64) throws {
        try queue.write { try $0.execute(sql: "UPDATE bodies SET input = x'00' WHERE event = ?", arguments: [event]) }
    }
    func forgetWords() throws { try queue.write { try $0.execute(sql: "INSERT INTO words(words) VALUES('delete-all')") } }

    private func pack(_ s: String) throws -> Data {
        let small = try (Data(s.utf8) as NSData).compressed(using: .lzfse) as Data
        guard let key else { return small }
        return Self.mark + (try AES.GCM.seal(small, using: key).combined!)
    }
    private func unpack(_ d: Data?) -> String? {
        guard var d else { return nil }
        if d.starts(with: Self.mark) {
            guard let key, let box = try? AES.GCM.SealedBox(combined: d.dropFirst(Self.mark.count)),
                let open = try? AES.GCM.open(box, using: key)
            else { return nil }
            d = open
        }
        guard let raw = try? (d as NSData).decompressed(using: .lzfse) else { return nil }
        return String(decoding: raw as Data, as: UTF8.self)
    }
}

extension Store {
    var canKeep: Bool { archiveLock.withLock { savesFullText } && !archive.isLocked }
    public func setSavesFullText(_ on: Bool) {
        archiveLock.withLock { savesFullText = on }
    }

    public var conversationsAreEncrypted: Bool { archive.isEncrypted }
    /// False if the copies stay locked because this is not their key.
    public func unlockConversations(_ key: SymmetricKey) throws -> Bool { try archive.unlock(key) }
    public func encryptConversations(_ key: SymmetricKey?) throws {
        archiveLock.lock()
        defer { archiveLock.unlock() }
        try archive.encrypt(key)
    }

    /// Copies the full text of up to `limit` events that have not been looked at yet, oldest
    /// first as agents delete those first. Returns how many it looked at.
    @discardableResult
    public func saveFullText(limit: Int = 400) throws -> Int {
        archiveLock.lock()
        defer { archiveLock.unlock() }
        guard savesFullText, !archive.isLocked else { return 0 }
        let rows = try pool.read {
            try Row.fetchAll(
                $0,
                sql: """
                    SELECT e.*, '' AS stitle, 'claudeCode' AS client,
                      e.copied AND EXISTS(SELECT 1 FROM events o WHERE \(Self.sameEvent) AND o.copied = 0) AS shared
                    FROM events e WHERE e.kept = 0 ORDER BY e.id LIMIT ?
                    """, arguments: [limit]
            ).map { (row: Self.event($0), shared: $0["shared"] as Bool) }
        }
        guard !rows.isEmpty else {
            let n = try archive.hideSecrets(limit: limit)
            return n > 0 ? n : try archive.indexMissing(limit: limit)
        }
        // A fork's copied rows are read from the original's saved text.
        // Saved a few megabytes at a time, as one text can be large.
        var bodies: [Archive.Body] = []
        var held = 0
        for r in rows {
            let e = r.row
            let long = (input: Writer.isClipped(e.preview), output: Writer.isClipped(e.result))
            guard !r.shared, long.input || long.output else { continue }
            autoreleasepool {
                let full = EventDetail.load(e)
                let input = long.input && full.input != e.preview ? full.input : nil
                let output = long.output && full.output != e.result ? full.output : nil
                guard input != nil || output != nil else { return }
                bodies.append(Archive.Body(event: e.id, ts: e.ts.timeIntervalSince1970, input: input, output: output))
                held += (input?.utf8.count ?? 0) + (output?.utf8.count ?? 0)
            }
            if held > 4 << 20 {
                try archive.save(bodies)
                (bodies, held) = ([], 0)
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
        guard savesFullText, !archive.isLocked else { return }
        // A call's result can come long after its arguments, which are then already saved.
        try archive.save(
            bodies.map { b in
                guard b.input == nil || b.output == nil, let old = archive.body(event: b.event, ts: b.ts) else { return b }
                return Archive.Body(event: b.event, ts: b.ts, input: b.input ?? old.input, output: b.output ?? old.output)
            })
    }

    /// Whether `o` is `e` or the row a fork copied it from.
    private static let sameEvent =
        "o.ts = e.ts AND o.kind = e.kind AND o.call_id IS e.call_id AND o.preview = e.preview AND o.result = e.result"

    /// Finds text in the saved full copies, as a table `hit` of events: the ones it was saved for and their copies in forks.
    func fullTextHits(_ text: String) -> (sql: String, argument: String)? {
        let found = archive.find(text)
        guard !found.isEmpty, let json = try? JSONSerialization.data(withJSONObject: found.map { [$0.event, $0.ts] as [Any] }) else {
            return nil
        }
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
            guard let hit = t.range(of: text, options: [.caseInsensitive, .diacriticInsensitive]) else { continue }
            // The agent's own file still has its secrets. They are hidden in a wide piece, so none is cut in half.
            let start = t.index(hit.lowerBound, offsetBy: -6000, limitedBy: t.startIndex) ?? t.startIndex
            let t = Redact.text(String(t[start..<(t.index(hit.upperBound, offsetBy: 6000, limitedBy: t.endIndex) ?? t.endIndex)]))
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
            try Row.fetchOne(
                $0,
                sql: """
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
