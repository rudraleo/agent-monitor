import Foundation
import GRDB

/// Claude Code counts some requests that it never writes down one by one, such as the prompts it suggests.
/// They are in the session's own total, which it saves when the session closes. What that total has beyond the
/// requests in the log is stored as one more row of usage, so both add up to the same.
enum Unlogged {
    static let agent = "unlogged"

    static func createTable(_ db: Database) throws {
        try db.execute(
            sql: """
                CREATE TABLE totals(
                  session TEXT NOT NULL, ts REAL NOT NULL, model TEXT NOT NULL, path TEXT NOT NULL, started REAL NOT NULL,
                  input INTEGER NOT NULL, cache_write INTEGER NOT NULL, write1h INTEGER NOT NULL, cache_read INTEGER NOT NULL,
                  output INTEGER NOT NULL, cost REAL NOT NULL, PRIMARY KEY(session, ts, model)) WITHOUT ROWID
                """)
    }

    /// Saves one "cost-state" record. It has no time of its own, so it gets that of the record before it.
    static func save(_ o: JSON, session: String, path: String, ts: Double, _ db: Database) throws {
        for (name, any) in o.obj("modelUsage") {
            guard let u = any as? JSON else { continue }
            // "claude-opus-5-6[1m]" is the same model with a larger window.
            let model = String(name.prefix { $0 != "[" })
            let write = u.int("cacheCreationInputTokens")
            try db.execute(
                sql: """
                    INSERT INTO totals VALUES (?,?,?,?,?,?,?,?,?,?,?) ON CONFLICT DO UPDATE SET path = excluded.path,
                      input = MAX(input, excluded.input), cache_write = MAX(cache_write, excluded.cache_write), write1h = MAX(write1h, excluded.write1h),
                      cache_read = MAX(cache_read, excluded.cache_read), output = MAX(output, excluded.output), cost = MAX(cost, excluded.cost)
                    """,
                arguments: [
                    session, ts, model, path, Double(o.int("startTime")) / 1000, u.int("inputTokens"), write,
                    min(write, u.int("cacheCreationEphemeral1hInputTokens")), u.int("cacheReadInputTokens"), u.int("outputTokens"),
                    (u["costUSD"] as? NSNumber)?.doubleValue ?? 0,
                ])
        }
    }

    /// Works out the difference again from all that is known of a session. Leaves it out when the total may cover something else.
    static func fill(_ session: String, _ db: Database) throws {
        guard try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM totals WHERE session = ?)", arguments: [session]) == true else {
            return
        }
        try db.execute(sql: "DELETE FROM usage WHERE session = ? AND agent = ?", arguments: [session, agent])
        // A fork's total may start from its original's, whose requests are counted there. After /clear, the total goes on
        // from the session before it in that folder.
        let shared =
            try Bool.fetchOne(
                db,
                sql: """
                    SELECT EXISTS(SELECT 1 FROM events WHERE session = ?1 AND copied = 1)
                      OR EXISTS(SELECT 1 FROM totals t JOIN sessions s ON s.id = t.session JOIN sessions o
                           ON o.client = s.client AND o.cwd = s.cwd AND o.machine = s.machine AND o.id != s.id
                         WHERE t.session = ?1 AND t.started < s.started - 60
                           AND EXISTS(SELECT 1 FROM usage u WHERE u.session = o.id AND u.ts >= t.started AND u.ts < s.started))
                      -- The session before it may be among the history that was deleted.
                      OR EXISTS(SELECT 1 FROM totals t JOIN sessions s ON s.id = t.session JOIN deleted d ON d.until BETWEEN t.started AND s.started
                         WHERE t.session = ?1 AND t.started < s.started - 60)
                      -- Part of the session itself may be, or what it was forked from.
                      OR EXISTS(SELECT 1 FROM deleted WHERE session = ?1)
                      OR EXISTS(SELECT 1 FROM usage u WHERE u.session = ?1 AND u.ts <= (SELECT MIN(ts) FROM totals WHERE session = ?1)
                         AND u.model NOT IN (SELECT model FROM totals WHERE session = ?1))
                    """, arguments: [session]) ?? true
        if shared { return }
        let all = try Row.fetchAll(db, sql: "SELECT * FROM totals WHERE session = ? ORDER BY model, ts", arguments: [session])
        for (model, rows) in Dictionary(grouping: all, by: { $0["model"] as String }) {
            var gaps: [(ts: Double, path: String, tokens: [Int], cost: Double)] = []
            for t in rows {
                let ts: Double = t["ts"]
                // A request can end just after the last record with a time.
                guard
                    let u = try Row.fetchOne(
                        db,
                        sql: """
                            SELECT COALESCE(SUM(input), 0) input, COALESCE(SUM(cache_write), 0) cache_write, COALESCE(SUM(write1h), 0) write1h,
                              COALESCE(SUM(cache_read), 0) cache_read, COALESCE(SUM(output), 0) output, COALESCE(SUM(listed), 0.0) listed
                            FROM usage WHERE session = ? AND model = ? AND ts <= ?
                            """, arguments: [session, model, ts + 2])
                else { continue }
                let tokens = ["input", "cache_write", "write1h", "cache_read", "output"].map { (t[$0] as Int) - (u[$0] as Int) }
                // Less than the log has: the total was started again at some point, so it can't be compared.
                guard tokens.allSatisfy({ $0 >= 0 }) else { continue }
                gaps.append((ts, t["path"], tokens, max(0, (t["cost"] as Double) - (u["listed"] as Double))))
            }
            // A request under way when a total was saved is in the log only later, so what a later total does not miss was never missing.
            for i in gaps.indices.dropLast().reversed() {
                gaps[i].tokens = zip(gaps[i].tokens, gaps[i + 1].tokens).map(min)
                gaps[i].cost = min(gaps[i].cost, gaps[i + 1].cost)
            }
            let priced = rows.contains { $0["cost"] as Double > 0 }
            var done = (tokens: [0, 0, 0, 0, 0], cost: 0.0)
            for g in gaps {
                let new = zip(g.tokens, done.tokens).map(-)
                let cost = priced ? g.cost - done.cost : nil
                guard new.contains(where: { $0 > 0 }) else { continue }
                done = (g.tokens, g.cost)
                try db.execute(
                    sql: """
                        INSERT INTO usage(client, msg_id, session, agent, path, ts, model, input, cache_write, cache_read, output, thinking, cost, listed, write1h)
                        VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11,0,COALESCE(\(Store.customCost), ?12),?12,?13)
                        """,
                    arguments: [
                        AgentClient.claudeCode.rawValue, "\(agent):\(session):\(g.ts):\(model)", session, agent, g.path, g.ts, model,
                        new[0], new[1], new[3], new[4], cost, new[2],
                    ])
            }
        }
    }

    /// The sessions given, and those whose total may cover one of them: they began in the same folder, with a total already running.
    static func fill(_ sessions: Set<String>, _ db: Database) throws {
        var all = sessions
        for s in sessions {
            all.formUnion(
                try String.fetchAll(
                    db,
                    sql: """
                        SELECT o.id FROM sessions s JOIN sessions o ON o.client = s.client AND o.cwd = s.cwd AND o.machine = s.machine AND o.id != s.id
                        WHERE s.id = ? AND EXISTS(SELECT 1 FROM totals t WHERE t.session = o.id AND t.started < o.started - 60)
                        """, arguments: [s]))
        }
        for s in all { try fill(s, db) }
    }

    static func fillAll(_ db: Database) throws {
        for s in try String.fetchAll(db, sql: "SELECT DISTINCT session FROM totals") { try fill(s, db) }
    }

    /// What a Claude Code file holds that was not kept when it was first read.
    struct Missed {
        var totals: [(record: JSON, ts: Double)] = [], pulls: [(record: JSON, ts: Double)] = []
        /// The skill and MCP server of each request that has one.
        var marks: [String: (skill: String, server: String)] = [:]
        var isEmpty: Bool { totals.isEmpty && pulls.isEmpty && marks.isEmpty }
    }
    static func missed(in path: String, upTo end: Int64) -> Missed {
        var found = Missed()
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe),
            [#"{"type":"cost-state""#, #""pr-link""#, #""attributionSkill""#, #""attributionMcpServer""#].contains(where: {
                data.range(of: Data($0.utf8)) != nil
            })
        else { return found }
        var last = 0.0
        let claude = ClaudeAdapter()
        _ = try? LineScanner.scan(path: path, from: 0, budget: .max) { line in
            if line.offset >= end { throw CancellationError() }
            guard !claude.skips(line), let o = line.json() else { return }
            if let t = Parse.date(o.str("timestamp")) { last = max(last, t) }
            switch o.str("type") {
            case "cost-state": found.totals.append((o, last))
            case "pr-link": found.pulls.append((o, Parse.date(o.str("timestamp")) ?? last))
            case "assistant":
                let mark = (skill: o.str("attributionSkill"), server: o.str("attributionMcpServer"))
                let id = o.obj("message").str("id")
                if !id.isEmpty, mark != ("", "") { found.marks[id] = mark }
            default: break
            }
        }
        return found
    }
}

/// Files read by an older version may hold what it did not look for. They are looked through again while the app
/// runs, because years of history would hold up its launch.
enum Again {
    static func createTable(_ db: Database) throws {
        try db.execute(
            sql:
                "CREATE TABLE again(path TEXT PRIMARY KEY) WITHOUT ROWID; INSERT INTO again SELECT path FROM files WHERE path LIKE '%.jsonl'"
        )
    }

    /// Goes on until the time is up. Returns whether it stored anything.
    static func look(_ store: Store, seconds: Double = 1) throws -> Bool {
        let paths = try store.pool.read { try String.fetchAll($0, sql: "SELECT path FROM again") }
        let end = Date().addingTimeInterval(seconds)
        var changed = false
        for path in paths where Date() < end {
            let name = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
            let (id, offset, started) = try store.pool.read { db -> (String, Int64, Double) in
                let s = try Row.fetchOne(
                    db, sql: "SELECT id, started FROM sessions WHERE id IN (?, ?)",
                    arguments: ["claudeCode:" + name, "codex:" + name.suffix(36)])
                return (
                    s?["id"] ?? "", try Int64.fetchOne(db, sql: "SELECT offset FROM files WHERE path = ?", arguments: [path]) ?? 0,
                    s?["started"] ?? 0
                )
            }
            // A subagent's file has no session of its own, but its requests are marked too.
            let onPlan = id.hasPrefix("codex:") && CodexAdapter.hasPlan(path)
            let m = id.hasPrefix("codex:") ? Unlogged.Missed() : Unlogged.missed(in: path, upTo: offset)
            try store.pool.write { db in
                if id.hasPrefix("claudeCode:") {
                    for t in m.totals { try Unlogged.save(t.record, session: id, path: path, ts: t.ts, db) }
                    if !m.totals.isEmpty { try Unlogged.fill([id], db) }
                    for p in m.pulls { try Pulls.save(p.record, session: id, path: path, ts: p.ts, db) }
                }
                for (request, mark) in m.marks {
                    try db.execute(
                        sql: "UPDATE usage SET skill = ?, server = ? WHERE client = 'claudeCode' AND msg_id = ?",
                        arguments: [mark.skill, mark.server, request])
                }
                if onPlan { try CodexAdapter.onPlan(id, since: started, db) }
                try db.execute(sql: "DELETE FROM again WHERE path = ?", arguments: [path])
            }
            if onPlan || !m.isEmpty { changed = true }
        }
        return changed
    }
}
