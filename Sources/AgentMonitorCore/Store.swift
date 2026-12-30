import Foundation
import GRDB

/// The app's own database: sessions, events, usage and resource samples.
/// Events keep a preview plus the source file position; full text is read back on demand.
public final class Store: @unchecked Sendable {
    public let pool: DatabasePool
    public let archive: Archive
    let archiveLock = NSLock()
    var savesFullText = true

    public static var defaultURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AgentMonitor/history.sqlite")
    }

    /// Keeps the files that reading needs, while no other program does.
    private var sideFiles: DatabaseQueue?

    public init(url: URL = Store.defaultURL) throws {
        // Conversation previews live here, so keep the folder private to this user.
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        var config = Configuration()
        config.prepareDatabase { try $0.execute(sql: "PRAGMA synchronous = NORMAL") }
        config.busyMode = .timeout(5)
        pool = try DatabasePool(path: url.path, configuration: config)
        try Self.migrator.migrate(pool)
        archive = try Archive(url: url.deletingLastPathComponent().appendingPathComponent("conversations.sqlite"))
        Self.keepPrivate(url)
        try fillPrices()
    }

    /// The folder is private too, but a copy of the files, or a folder made by hand, may not be.
    static func keepPrivate(_ url: URL) {
        let dir = url.deletingLastPathComponent().path
        for name in [url.lastPathComponent, "conversations.sqlite"] {
            // SQLite gives the side files it makes later the same rights as the database.
            for end in ["", "-wal", "-shm", "-journal"] { chmod(dir + "/" + name + end, 0o600) }
        }
        if url == defaultURL { chmod(dir, 0o700) }
    }

    /// Opens the app's history for reading only, for the command line and for agents.
    public init(reading url: URL) throws {
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw ToolError("There is no history yet. Open Agent Monitor once first.")
        }
        var config = Configuration()
        config.readonly = true
        config.busyMode = .timeout(5)
        func open() throws -> DatabasePool {
            let p = try DatabasePool(path: url.path, configuration: config)
            _ = try p.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM sqlite_master") }
            return p
        }
        do { pool = try open() } catch let e as DatabaseError where e.resultCode == .SQLITE_CANTOPEN {
            // SQLite removes the two files beside the history when the last program closes it, and reading alone
            // can't make them again. This connection does, and changes nothing in the history.
            var other = Configuration()
            other.busyMode = .timeout(5)
            other.prepareDatabase { try $0.execute(sql: "PRAGMA query_only = 1") }
            let q = try DatabaseQueue(path: url.path, configuration: other)
            _ = try q.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM sqlite_master") }
            sideFiles = q
            pool = try open()
        }
        guard try pool.read(Self.migrator.hasCompletedMigrations) else {
            throw ToolError("The history is from another version. Open Agent Monitor once to update it.")
        }
        archive = try Archive(url: url.deletingLastPathComponent().appendingPathComponent("conversations.sqlite"), readonly: true)
    }

    /// Prompts that a Claude project's coordinator passed on. The index `events_project` holds only these.
    private static func fromProject(_ table: String = "") -> String {
        "\(table)kind = 'prompt' AND substr(\(table)preview, 1, 6) IN ('<wake ', '<relay')"
    }

    private static var migrator: DatabaseMigrator {
        var m = DatabaseMigrator()
        m.registerMigration("v1") { db in
            try db.execute(
                sql: """
                    CREATE TABLE files(
                      path TEXT PRIMARY KEY, offset INTEGER NOT NULL, state BLOB NOT NULL);
                    CREATE TABLE sessions(
                      id TEXT PRIMARY KEY, client TEXT NOT NULL, native_id TEXT NOT NULL,
                      title TEXT NOT NULL, cwd TEXT NOT NULL, model TEXT NOT NULL,
                      branch TEXT NOT NULL, version TEXT NOT NULL, entrypoint TEXT NOT NULL,
                      permission_mode TEXT NOT NULL, effort TEXT NOT NULL,
                      started REAL NOT NULL, last REAL NOT NULL,
                      context_tokens INTEGER NOT NULL, context_window INTEGER NOT NULL,
                      compactions INTEGER NOT NULL, context BLOB);
                    CREATE INDEX sessions_last ON sessions(last);
                    CREATE TABLE agents(
                      session TEXT NOT NULL, id TEXT NOT NULL, type TEXT NOT NULL,
                      description TEXT NOT NULL, model TEXT NOT NULL,
                      started REAL NOT NULL, last REAL NOT NULL, PRIMARY KEY(session, id));
                    CREATE TABLE events(
                      id INTEGER PRIMARY KEY, session TEXT NOT NULL, agent TEXT NOT NULL,
                      ts REAL NOT NULL, kind TEXT NOT NULL, tool TEXT NOT NULL, call_id TEXT,
                      title TEXT NOT NULL, preview TEXT NOT NULL, result TEXT NOT NULL DEFAULT '',
                      status TEXT NOT NULL, decision TEXT NOT NULL DEFAULT '', duration_ms INTEGER,
                      path TEXT NOT NULL, off INTEGER NOT NULL, len INTEGER NOT NULL,
                      roff INTEGER NOT NULL DEFAULT 0, rlen INTEGER NOT NULL DEFAULT 0,
                      copied INTEGER NOT NULL DEFAULT 0);
                    CREATE INDEX events_session ON events(session, ts);
                    CREATE INDEX events_ts ON events(ts);
                    CREATE INDEX events_tool ON events(tool, ts) WHERE kind = 'tool';
                    CREATE UNIQUE INDEX events_call ON events(session, call_id) WHERE call_id IS NOT NULL;
                    CREATE INDEX events_path ON events(path);
                    CREATE TABLE usage(
                      client TEXT NOT NULL, msg_id TEXT NOT NULL, session TEXT NOT NULL,
                      agent TEXT NOT NULL, path TEXT NOT NULL, ts REAL NOT NULL, model TEXT NOT NULL,
                      input INTEGER NOT NULL, cache_write INTEGER NOT NULL, cache_read INTEGER NOT NULL,
                      output INTEGER NOT NULL, thinking INTEGER NOT NULL, cost REAL,
                      PRIMARY KEY(client, msg_id));
                    CREATE INDEX usage_session ON usage(session, ts);
                    CREATE INDEX usage_ts ON usage(ts);
                    CREATE TABLE samples(
                      key TEXT NOT NULL, ts REAL NOT NULL, cpu REAL NOT NULL,
                      memory REAL NOT NULL, watts REAL NOT NULL, PRIMARY KEY(key, ts)) WITHOUT ROWID;
                    """)
        }
        m.registerMigration("v2") { db in
            try db.execute(
                sql: """
                    CREATE TABLE alerts(
                      id INTEGER PRIMARY KEY, ts REAL NOT NULL, kind TEXT NOT NULL, key TEXT NOT NULL,
                      session TEXT, title TEXT NOT NULL, body TEXT NOT NULL);
                    CREATE INDEX alerts_ts ON alerts(ts);
                    """)
        }
        m.registerMigration("v3") { db in
            // How a session was signed in from `since` until its next row.
            try db.execute(
                sql:
                    "CREATE TABLE billing(session TEXT NOT NULL, since REAL NOT NULL, kind TEXT NOT NULL, PRIMARY KEY(session, since)) WITHOUT ROWID"
            )
        }
        m.registerMigration("v4") { db in
            // `kept` is 1 once an event's full text has been dealt with by the archive.
            // Alerts from before they could be marked as seen count as seen.
            try db.execute(
                sql: """
                    ALTER TABLE events ADD COLUMN kept INTEGER NOT NULL DEFAULT 0;
                    CREATE INDEX events_unkept ON events(id) WHERE kept = 0;
                    ALTER TABLE alerts ADD COLUMN seen INTEGER NOT NULL DEFAULT 0;
                    UPDATE alerts SET seen = 1;
                    """)
        }
        m.registerMigration("v5") { db in
            // `listed` is the cost at published prices, or as the agent recorded it; `cost` also follows prices the user sets.
            try db.execute(
                sql: """
                    ALTER TABLE usage ADD COLUMN listed REAL;
                    UPDATE usage SET listed = cost;
                    CREATE TABLE prices(model TEXT PRIMARY KEY, input REAL NOT NULL, write REAL NOT NULL, read REAL NOT NULL, output REAL NOT NULL) WITHOUT ROWID;
                    CREATE TABLE deliveries(id INTEGER PRIMARY KEY, ts REAL NOT NULL, webhook TEXT NOT NULL, title TEXT NOT NULL, attempts INTEGER NOT NULL, problem TEXT);
                    ALTER TABLE sessions ADD COLUMN machine TEXT NOT NULL DEFAULT '';
                    """)
        }
        m.registerMigration("v6") { db in
            // These hold every column that the session list and the tool totals add up, so neither reads the events themselves.
            try db.execute(
                sql: """
                    DROP INDEX events_tool;
                    CREATE INDEX events_tool ON events(tool, ts, copied, status, duration_ms, session) WHERE kind = 'tool';
                    CREATE INDEX events_calls ON events(session, status, copied) WHERE kind = 'tool';
                    """)
        }
        m.registerMigration("v7") { db in
            // Sessions started from a Claude project had no title. Their prompts are saved, so nothing needs reading again.
            let prompts = try Row.fetchAll(
                db,
                sql: """
                    SELECT e.session, e.path, e.preview FROM events e JOIN sessions s ON s.id = e.session
                    WHERE s.client = 'claudeCode' AND s.title = 'Untitled session'
                      AND e.kind = 'prompt' AND e.agent = '' AND e.preview LIKE '<wake %' ORDER BY e.ts, e.id
                    """)
            var done: Set<String> = []
            for p in prompts {
                let session: String = p["session"]
                let path: String = p["path"]
                let title = Parse.claudeTitle(p["preview"])
                guard !title.isEmpty, done.insert(session).inserted else { continue }
                try db.execute(sql: "UPDATE sessions SET title = ? WHERE id = ?", arguments: [Writer.clip(title, 200), session])
                // The next read of the file saves the title from here.
                guard let data = try Data.fetchOne(db, sql: "SELECT state FROM files WHERE path = ?", arguments: [path]),
                    var state = try? JSONDecoder().decode(FileState.self, from: data), state.title.isEmpty
                else { continue }
                state.title = title
                try db.execute(sql: "UPDATE files SET state = ? WHERE path = ?", arguments: [try JSONEncoder().encode(state), path])
            }
        }
        m.registerMigration("v8") { db in
            try db.execute(sql: "CREATE INDEX events_project ON events(session, agent) WHERE \(fromProject())")
        }
        m.registerMigration("v9") { db in
            // Grok Build sessions had no folder. It is in the path of their file.
            let rows = try Row.fetchAll(
                db, sql: "SELECT id, native_id FROM sessions WHERE client = 'grokDesktop' AND cwd = '' AND machine = ''")
            for r in rows {
                let session: String = r["id"]
                guard let path = try String.fetchOne(db, sql: "SELECT path FROM events WHERE session = ? LIMIT 1", arguments: [session]),
                    let cwd = CursorAdapter.folder(ofTranscript: path)
                else { continue }
                try db.execute(sql: "UPDATE sessions SET cwd = ? WHERE id = ?", arguments: [cwd, session])
            }
        }
        m.registerMigration("v10") { db in
            // The latest report of each plan limit, one row for each window.
            try db.execute(
                sql:
                    "CREATE TABLE limits(client TEXT NOT NULL, name TEXT NOT NULL, minutes INTEGER NOT NULL, used REAL NOT NULL, resets REAL NOT NULL, ts REAL NOT NULL, PRIMARY KEY(client, name, minutes)) WITHOUT ROWID"
            )
        }
        m.registerMigration("v11") { db in
            // Text read before secrets were hidden.
            var last: Int64 = 0
            while true {
                let rows = try Row.fetchAll(
                    db, sql: "SELECT id, title, preview, result FROM events WHERE id > ? ORDER BY id LIMIT 2000", arguments: [last])
                guard let end = rows.last else { break }
                last = end["id"]
                for r in rows {
                    let old: [String] = [r["title"], r["preview"], r["result"]]
                    let new = old.map(Redact.text)
                    if new != old {
                        try db.execute(
                            sql: "UPDATE events SET title = ?, preview = ?, result = ? WHERE id = ?",
                            arguments: [new[0], new[1], new[2], r["id"] as Int64])
                    }
                }
            }
            for r in try Row.fetchAll(db, sql: "SELECT id, title FROM sessions") {
                let old: String = r["title"]
                let new = Redact.text(old)
                if new != old { try db.execute(sql: "UPDATE sessions SET title = ? WHERE id = ?", arguments: [new, r["id"] as String]) }
            }
        }
        m.registerMigration("v12") { db in
            // Calls a fork copied, which were missed when the original's start had moved.
            try db.execute(
                sql: """
                    CREATE INDEX events_copies ON events(call_id) WHERE kind = 'tool';
                    UPDATE events SET copied = 1 WHERE kind = 'tool' AND copied = 0 AND length(call_id) >= 16 AND EXISTS(
                      SELECT 1 FROM events o WHERE o.kind = 'tool' AND o.call_id = events.call_id AND o.tool = events.tool
                        AND o.session != events.session AND o.copied = 0 AND o.id < events.id);
                    UPDATE events SET copied = 0 WHERE kind = 'tool' AND copied = 1 AND length(call_id) >= 16
                      AND id = (SELECT MIN(o.id) FROM events o WHERE o.kind = 'tool' AND o.call_id = events.call_id AND o.tool = events.tool)
                      AND NOT EXISTS(SELECT 1 FROM events o WHERE o.kind = 'tool' AND o.call_id = events.call_id AND o.tool = events.tool AND o.copied = 0);
                    ALTER TABLE usage ADD COLUMN write1h INTEGER NOT NULL DEFAULT 0;
                    """)
            for r in try Row.fetchAll(db, sql: "SELECT id, title, body FROM alerts") {
                let old: [String] = [r["title"], r["body"]]
                let new = old.map(Redact.text)
                if new != old {
                    try db.execute(
                        sql: "UPDATE alerts SET title = ?, body = ? WHERE id = ?", arguments: [new[0], new[1], r["id"] as Int64])
                }
            }
            // Sessions used to belong to the folder they were in last.
            for path in try String.fetchAll(db, sql: "SELECT path FROM files WHERE path LIKE '%.jsonl'") {
                let id = "claudeCode:" + ((path as NSString).lastPathComponent as NSString).deletingPathExtension
                guard let cwd = try String.fetchOne(db, sql: "SELECT cwd FROM sessions WHERE id = ?", arguments: [id]),
                    let p = ClaudeAdapter.project(cwd, file: path), p != cwd
                else { continue }
                try db.execute(sql: "UPDATE sessions SET cwd = ? WHERE id = ?", arguments: [p, id])
            }
        }
        m.registerMigration("v13") { db in
            // The title Claude Code made used to replace the one the person chose.
            for r in try Row.fetchAll(db, sql: "SELECT path, state FROM files WHERE path LIKE '%.jsonl'") {
                let path: String = r["path"]
                let id = "claudeCode:" + ((path as NSString).lastPathComponent as NSString).deletingPathExtension
                guard try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM sessions WHERE id = ?)", arguments: [id]) == true,
                    let title = ClaudeAdapter.chosenTitle(in: path),
                    var state = try? JSONDecoder().decode(FileState.self, from: r["state"] as Data)
                else { continue }
                (state.title, state.titleIsGenerated, state.titleIsChosen) = (title, true, true)
                try db.execute(sql: "UPDATE files SET state = ? WHERE path = ?", arguments: [try JSONEncoder().encode(state), path])
                try db.execute(sql: "UPDATE sessions SET title = ? WHERE id = ?", arguments: [Writer.clip(Redact.text(title), 200), id])
            }
        }
        m.registerMigration("v14") { db in
            try Unlogged.createTable(db)
            try Again.createTable(db)
        }
        m.registerMigration("v15") { db in
            // `next` in `backlog` is how far down looking for risky calls has got.
            // `deleted` says until when a session's history was deleted, and `gone` which requests and calls went with it.
            try db.execute(
                sql: """
                    ALTER TABLE usage ADD COLUMN skill TEXT NOT NULL DEFAULT '';
                    ALTER TABLE usage ADD COLUMN server TEXT NOT NULL DEFAULT '';
                    ALTER TABLE events ADD COLUMN risk TEXT NOT NULL DEFAULT '';
                    ALTER TABLE events ADD COLUMN risk_what TEXT NOT NULL DEFAULT '';
                    CREATE INDEX events_risk ON events(ts) WHERE risk != '';
                    CREATE INDEX events_prompts ON events(session, ts) WHERE kind = 'prompt';
                    CREATE TABLE pulls(session TEXT NOT NULL, url TEXT NOT NULL, name TEXT NOT NULL, ts REAL NOT NULL, path TEXT NOT NULL, PRIMARY KEY(session, url)) WITHOUT ROWID;
                    CREATE TABLE marks(session TEXT PRIMARY KEY, pinned INTEGER NOT NULL, tags TEXT NOT NULL, note TEXT NOT NULL) WITHOUT ROWID;
                    CREATE TABLE deleted(session TEXT PRIMARY KEY, until REAL NOT NULL) WITHOUT ROWID;
                    CREATE TABLE gone(id TEXT PRIMARY KEY) WITHOUT ROWID;
                    CREATE TABLE backlog(name TEXT PRIMARY KEY, next INTEGER NOT NULL) WITHOUT ROWID;
                    INSERT INTO backlog SELECT 'risk', m FROM (SELECT MAX(id) m FROM events) WHERE m IS NOT NULL;
                    INSERT OR IGNORE INTO again SELECT path FROM files WHERE path LIKE '%.jsonl';
                    """)
        }
        return m
    }

    // MARK: Billing

    /// Returns true if this changed what is known about the session.
    func saveBilling(session: String, kind: Billing, processStarted: Date, now: Date) throws -> Bool {
        try pool.write { db in
            let last = try Row.fetchOne(
                db, sql: "SELECT since, kind FROM billing WHERE session = ? ORDER BY since DESC LIMIT 1", arguments: [session])
            if let last, last["kind"] == kind.rawValue { return false }
            // A session resumed by a new process changes when that process began;
            // one already seen in this process changed its sign-in just now.
            let started = processStarted.timeIntervalSince1970
            let since = last.map { ($0["since"] as Double) >= started } == true ? now.timeIntervalSince1970 : started
            try db.execute(sql: "INSERT OR REPLACE INTO billing VALUES (?,?,?)", arguments: [session, since, kind.rawValue])
            return true
        }
    }

    /// Splits cost by who pays. Claude usage with no saved sign-in counts as the plan's from `planSince`.
    public func billing(since: Date, planSince: Date?, project: String = "", client: AgentClient? = nil) throws -> BillingSplit {
        try pool.read { db in
            var out = BillingSplit()
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT COALESCE(
                      (SELECT b.kind FROM billing b WHERE b.session = u.session AND b.since <= u.ts ORDER BY b.since DESC LIMIT 1),
                      CASE WHEN u.client = 'claudeCode' AND u.ts >= ? THEN 'assumed' ELSE 'unknown' END) k, SUM(u.cost) c
                    FROM usage u WHERE u.ts >= ?\(project.isEmpty ? "" : " AND u.session IN (SELECT id FROM sessions WHERE cwd = ?)")\(client == nil ? "" : " AND u.client = ?") GROUP BY k
                    """,
                arguments: StatementArguments(
                    [planSince?.timeIntervalSince1970 ?? .greatestFiniteMagnitude, since.timeIntervalSince1970]
                        as [any DatabaseValueConvertible])
                    + StatementArguments((project.isEmpty ? [] : [project]) + (client.map { [$0.rawValue] } ?? [])))
            for r in rows {
                let cost: Double = r["c"] ?? 0
                switch r["k"] as String {
                case "subscription": out.subscription += cost
                case "assumed":
                    out.subscription += cost
                    out.assumed += cost
                case "api": out.api += cost
                default: out.unknown += cost
                }
            }
            return out
        }
    }

    // MARK: Alerts

    public func record(_ alerts: [FiredAlert]) throws {
        try pool.write { db in
            for a in alerts {
                try db.execute(
                    sql: "INSERT INTO alerts(ts, kind, key, session, title, body) VALUES (?,?,?,?,?,?)",
                    arguments: [a.ts.timeIntervalSince1970, a.kind.rawValue, a.key, a.session, a.title, a.body])
            }
        }
    }

    public func alerts(limit: Int = 100) throws -> [FiredAlert] {
        try pool.read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM alerts ORDER BY ts DESC LIMIT ?", arguments: [limit]).compactMap { r in
                AlertKind(rawValue: r["kind"]).map {
                    var a = FiredAlert(
                        ts: Date(timeIntervalSince1970: r["ts"]), kind: $0, key: r["key"], session: r["session"], title: r["title"],
                        body: r["body"])
                    a.row = r["id"]
                    a.seen = r["seen"]
                    return a
                }
            }
        }
    }

    public func unseenAlerts() throws -> Int {
        try pool.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM alerts WHERE seen = 0") ?? 0 }
    }

    /// Marks one alert as seen, or every one when `row` is nil.
    public func markSeen(row: Int64? = nil) throws {
        try pool.write {
            try $0.execute(sql: "UPDATE alerts SET seen = 1 WHERE seen = 0 AND (? IS NULL OR id = ?)", arguments: [row, row])
        }
    }

    /// A question that has been answered needs no more attention.
    public func markAnswered(session: String) throws {
        try pool.write {
            try $0.execute(sql: "UPDATE alerts SET seen = 1 WHERE seen = 0 AND kind = 'needsYou' AND session = ?", arguments: [session])
        }
    }

    /// Failed tool calls and API errors per session, without a fork's copied history.
    public func failures(since: Date) throws -> [String: Int] {
        try pool.read {
            let rows = try Row.fetchAll(
                $0,
                sql: """
                    SELECT session, COUNT(*) n FROM events
                    WHERE ts >= ? AND copied = 0 AND (kind = 'error' OR (kind = 'tool' AND status = 'error')) GROUP BY session
                    """, arguments: [since.timeIntervalSince1970])
            return Dictionary(uniqueKeysWithValues: rows.map { ($0["session"], $0["n"]) })
        }
    }

    /// When each alert last fired: within a day, or ever for those that are told once.
    public func lastFired() throws -> [String: Date] {
        try pool.read { db in
            let rows = try Row.fetchAll(
                db,
                sql:
                    "SELECT kind || ':' || key id, MAX(ts) t FROM alerts WHERE ts > ? OR kind IN (\(AlertKind.allCases.filter { $0.cooldown == .infinity }.map { "'\($0.rawValue)'" }.joined(separator: ","))) GROUP BY kind, key",
                arguments: [Date().timeIntervalSince1970 - 86400])
            return Dictionary(uniqueKeysWithValues: rows.map { ($0["id"], Date(timeIntervalSince1970: $0["t"])) })
        }
    }

    /// The typical size at which each agent compacts, once seen in three sessions.
    private static func compactionPoints(_ db: Database) throws -> [AgentClient: Int] {
        let rows = try Row.fetchAll(
            db,
            sql: """
                SELECT client, json_extract(CAST(context AS TEXT), '$.lastCompactionAt') at
                FROM sessions WHERE at > 0 ORDER BY at
                """)
        return Dictionary(grouping: rows) { $0["client"] as String }.reduce(into: [:]) { out, g in
            guard let c = AgentClient(rawValue: g.key), g.value.count >= 3 else { return }
            out[c] = g.value[g.value.count / 2]["at"]
        }
    }

    // MARK: Sessions

    public func sessions(since: Date? = nil, planSince: Date? = nil) throws -> [SessionRow] {
        try pool.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT s.*, m.pinned, m.tags, m.note, u.input, u.cached, u.output, u.cost, e.calls, e.errors, e.copied, a.n AS subagents, a.last AS agents_last,
                      (SELECT b.kind FROM billing b WHERE b.session = s.id ORDER BY b.since DESC LIMIT 1) AS billing,
                      EXISTS(SELECT 1 FROM events p WHERE p.session = s.id AND p.agent = '' AND \(Self.fromProject("p."))) AS in_project,
                      -- The last call copied is from the session it was copied from, and not from that one's own original.
                      CASE WHEN e.copied > 0 THEN (SELECT o.session FROM events c JOIN events o ON o.call_id = c.call_id AND o.kind = 'tool'
                        AND o.copied = 0 AND o.session != c.session
                        WHERE c.session = s.id AND c.kind = 'tool' AND c.copied = 1 ORDER BY c.ts DESC, o.ts DESC LIMIT 1) END AS parent
                    FROM sessions s
                    LEFT JOIN (SELECT session, SUM(input) input, SUM(cache_write + cache_read) cached,
                               SUM(output) output, SUM(cost) cost FROM usage GROUP BY session) u
                      ON u.session = s.id
                    LEFT JOIN (SELECT session, SUM(copied = 0) calls, SUM(status = 'error' AND copied = 0) errors,
                               SUM(copied) copied FROM events WHERE kind = 'tool' GROUP BY session) e ON e.session = s.id
                    LEFT JOIN (SELECT session, COUNT(*) n, MAX(last) last FROM agents GROUP BY session) a ON a.session = s.id
                    LEFT JOIN marks m ON m.session = s.id
                    WHERE s.last >= ? AND (s.model != '' OR e.calls > 0 OR e.copied > 0 OR EXISTS(SELECT 1 FROM events p WHERE p.session = s.id AND p.kind = 'reply')) ORDER BY s.last DESC
                    """, arguments: [since?.timeIntervalSince1970 ?? 0])
            let points = try Self.compactionPoints(db)
            return rows.compactMap(Self.session).map { s in
                var s = s
                if s.billing == .unknown, s.client == .claudeCode, let planSince, s.last >= planSince { s.billing = .subscription }
                s.contextLimit = [s.contextWindow, points[s.client] ?? 0].filter { $0 > 0 }.min() ?? 0
                return s
            }
        }
    }

    private static func session(_ r: Row) -> SessionRow? {
        guard let client = AgentClient(rawValue: r["client"]) else { return nil }
        return SessionRow(
            id: r["id"], client: client, nativeID: r["native_id"], title: r["title"], cwd: r["cwd"],
            model: r["model"], branch: r["branch"], version: r["version"],
            entrypoint: r["entrypoint"], permissionMode: r["permission_mode"], effort: r["effort"],
            started: Date(timeIntervalSince1970: r["started"]),
            last: Date(timeIntervalSince1970: r["last"]),
            lastActivity: Date(timeIntervalSince1970: max(r["last"], r["agents_last"] ?? 0)),
            contextTokens: r["context_tokens"], contextWindow: r["context_window"],
            compactions: r["compactions"], tokensIn: r["input"] ?? 0, tokensCached: r["cached"] ?? 0,
            tokensOut: r["output"] ?? 0, cost: r["cost"], toolCalls: r["calls"] ?? 0,
            toolErrors: r["errors"] ?? 0, subagents: r["subagents"] ?? 0, copiedCalls: r["copied"] ?? 0,
            billing: (r["billing"] as String?).flatMap(Billing.init(rawValue:)) ?? .unknown, machine: r["machine"],
            inProject: r["in_project"] ?? false, parent: r["parent"],
            mark: SessionMark(pinned: r["pinned"] ?? false, tags: SessionMark.tags(r["tags"] ?? ""), note: r["note"] ?? ""))
    }

    public func context(session: String) throws -> ContextBreakdown? {
        try pool.read { db in
            guard
                let r = try Row.fetchOne(
                    db, sql: "SELECT context, context_tokens, context_window, compactions FROM sessions WHERE id = ?",
                    arguments: [session]),
                let data: Data = r["context"],
                let ledger = try? JSONDecoder().decode(ContextLedger.self, from: data)
            else { return nil }
            return ledger.breakdown(
                total: r["context_tokens"], window: r["context_window"], compactions: r["compactions"])
        }
    }

    public func subagents(session: String) throws -> [SubagentRow] {
        try pool.read { db in
            try Row.fetchAll(
                db,
                sql: """
                    SELECT a.*, (SELECT SUM(input + cache_write + cache_read + output) FROM usage u
                                 WHERE u.session = a.session AND u.agent = a.id) tokens,
                           (SELECT SUM(cost) FROM usage u WHERE u.session = a.session AND u.agent = a.id) cost,
                           (SELECT COUNT(*) FROM events e WHERE e.session = a.session AND e.agent = a.id
                            AND e.kind = 'tool') calls
                    FROM agents a WHERE a.session = ? ORDER BY a.started DESC
                    """, arguments: [session]
            ).map {
                SubagentRow(
                    id: $0["id"], type: $0["type"], description: $0["description"], model: $0["model"],
                    started: Date(timeIntervalSince1970: $0["started"]),
                    last: Date(timeIntervalSince1970: $0["last"]), tokens: $0["tokens"] ?? 0,
                    cost: $0["cost"], toolCalls: $0["calls"])
            }
        }
    }

    /// The ids of each session's subagents.
    public func subagentIDs() throws -> [String: Set<String>] {
        try pool.read { db in
            try Row.fetchAll(db, sql: "SELECT session, id FROM agents").reduce(into: [:]) {
                $0[$1["session"] as String, default: []].insert($1["id"])
            }
        }
    }

    /// How many subagents of each session wrote something since `date`.
    public func activeSubagents(since date: Date) throws -> [String: Int] {
        try pool.read {
            let rows = try Row.fetchAll(
                $0, sql: "SELECT session, COUNT(*) n FROM agents WHERE last >= ? GROUP BY session", arguments: [date.timeIntervalSince1970])
            return Dictionary(uniqueKeysWithValues: rows.map { ($0["session"], $0["n"]) })
        }
    }

    // MARK: Events

    public struct EventFilter: Sendable, Equatable {
        public var session: String?
        public var agent: String?
        public var kinds: Set<EventKind> = []
        public var tool: String?
        public var errorsOnly = false
        /// Leaves out what a fork copied from its original.
        public var ownOnly = false
        public var search = ""
        public var limit = 300
        public init() {}
    }

    /// Newest first.
    public func events(_ f: EventFilter) throws -> [EventRow] {
        var clauses = ["1"]
        var args: [DatabaseValueConvertible] = []
        if let s = f.session {
            clauses.append("e.session = ?")
            args.append(s)
        } else {
            clauses.append("e.copied = 0")
        }
        if f.ownOnly { clauses.append("e.copied = 0") }
        if let a = f.agent {
            clauses.append("e.agent = ?")
            args.append(a)
        }
        if let t = f.tool {
            clauses.append("e.kind = 'tool' AND e.tool = ?")
            args.append(t)
        }
        if !f.kinds.isEmpty {
            clauses.append("e.kind IN (\(f.kinds.map { _ in "?" }.joined(separator: ",")))")
            args += f.kinds.map(\.rawValue)
        }
        if f.errorsOnly { clauses.append("(e.status = 'error' OR e.kind = 'error')") }
        let hits = f.search.isEmpty ? nil : fullTextHits(f.search)
        if !f.search.isEmpty {
            clauses.append(
                "(instr(lower(e.title), ?) OR instr(lower(e.preview), ?) OR instr(lower(e.result), ?) OR instr(lower(e.tool), ?)\(hits == nil ? "" : " OR e.id IN hit"))"
            )
            args += Array(repeating: f.search.lowercased(), count: 4)
        }
        if let hits { args.insert(hits.argument, at: 0) }
        args.append(f.limit)
        let sql = """
            \(hits?.sql ?? "") SELECT e.*, s.title AS stitle, s.client AS client FROM events e
            JOIN sessions s ON s.id = e.session
            WHERE \(clauses.joined(separator: " AND ")) ORDER BY e.ts DESC, e.id DESC LIMIT ?
            """
        var rows = try pool.read { db in
            try Row.fetchAll(db, sql: sql, arguments: StatementArguments(args)).map(Self.event)
        }
        guard hits != nil else { return rows }
        // Where the shortened text doesn't show the match, show the part that does.
        for i in rows.indices {
            let e = rows[i]
            if ![e.title, e.preview, e.result, e.tool].contains(where: { $0.lowercased().contains(f.search.lowercased()) }) {
                rows[i].excerpt = excerpt(e, around: f.search)
            }
        }
        return rows
    }

    static func event(_ r: Row) -> EventRow {
        EventRow(
            id: r["id"], session: r["session"], agent: r["agent"],
            ts: Date(timeIntervalSince1970: r["ts"]),
            kind: EventKind(rawValue: r["kind"]) ?? .system, tool: r["tool"],
            title: r["title"], preview: r["preview"], result: r["result"],
            status: r["status"], decision: r["decision"], durationMS: r["duration_ms"],
            path: r["path"], offset: r["off"], length: r["len"], resultOffset: r["roff"],
            resultLength: r["rlen"], sessionTitle: r["stitle"],
            client: AgentClient(rawValue: r["client"]) ?? .claudeCode)
    }

    /// Whether the session has moved on since `date`: a call started or returned, or
    /// anything was said. Hook rows are ignored, as the alert itself can cause one.
    public func hasProgress(session: String, since date: Date) throws -> Bool {
        let t = date.timeIntervalSince1970
        return try pool.read {
            try Bool.fetchOne(
                $0,
                sql: """
                    SELECT EXISTS(SELECT 1 FROM events WHERE session = ? AND ts > ? AND kind != 'hook'
                      AND ts + COALESCE(duration_ms, 0) / 1000.0 > ?)
                    """, arguments: [session, t - 86400, t]) ?? false
        }
    }

    /// The newest call with no result yet, which is the one a permission prompt is about.
    public func unansweredCall(session: String) throws -> String? {
        try pool.read {
            try Row.fetchOne(
                $0,
                sql: "SELECT tool, title FROM events WHERE session = ? AND kind = 'tool' AND status = 'running' ORDER BY ts DESC LIMIT 1",
                arguments: [session]
            ).map { "\(ToolName.short($0["tool"])): \($0["title"] as String)" }
        }
    }

    public func toolStats(since: Date, session: String? = nil) throws -> [ToolStat] {
        try pool.read { db in
            try Row.fetchAll(
                db,
                sql: """
                    SELECT tool, COUNT(*) calls, SUM(status = 'error') errors, AVG(duration_ms) av,
                           MAX(duration_ms) mx, SUM(duration_ms) tot, MAX(ts) last
                    FROM events WHERE kind = 'tool' AND ts >= ?1 AND copied = 0 AND (session = ?2 OR ?2 IS NULL)
                    GROUP BY tool ORDER BY calls DESC
                    """, arguments: [since.timeIntervalSince1970, session]
            ).map {
                ToolStat(
                    name: $0["tool"], calls: $0["calls"], errors: $0["errors"], averageMS: $0["av"] ?? 0,
                    maxMS: $0["mx"] ?? 0, totalMS: $0["tot"] ?? 0,
                    last: Date(timeIntervalSince1970: $0["last"]))
            }
        }
    }

    // MARK: Usage

    public func models() throws -> [ModelUse] {
        try pool.read {
            try Row.fetchAll(
                $0, sql: "SELECT model, COUNT(*) FILTER (WHERE agent != '\(Unlogged.agent)') n, MAX(ts) t FROM usage GROUP BY model"
            ).map {
                ModelUse(model: $0["model"], requests: $0["n"], last: Date(timeIntervalSince1970: $0["t"]))
            }
        }
    }

    public enum Grouping: String, CaseIterable, Sendable {
        case model = "Model"
        case project = "Project"
        case branch = "Branch"
        case client = "Agent"
    }

    public func usage(since: Date, by g: Grouping) throws -> [UsageGroup] {
        let key =
            switch g {
            case .model: "u.model"
            case .project: "s.cwd"
            case .branch: "s.cwd || char(10) || s.branch"
            case .client: "u.client"
            }
        return try pool.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT \(key) k, COUNT(*) FILTER (WHERE u.agent != '\(Unlogged.agent)') n, SUM(u.input) i, SUM(u.cache_write) w, SUM(u.cache_read) r,
                           SUM(u.output) o, SUM(u.cost) c
                    FROM usage u JOIN sessions s ON s.id = u.session WHERE u.ts >= ?
                    GROUP BY k ORDER BY c DESC, o DESC
                    """, arguments: [since.timeIntervalSince1970])
            let folders = Dictionary(grouping: g == .branch ? Set(rows.map { ($0["k"] as String).components(separatedBy: "\n")[0] }) : []) {
                ($0 as NSString).lastPathComponent
            }
            return rows.map {
                var name: String = $0["k"]
                if g == .project { name = name.isEmpty ? "Unknown project" : (name as NSString).abbreviatingWithTildeInPath }
                if g == .branch {
                    let p = name.components(separatedBy: "\n")
                    let branch = p.count > 1 && !p[1].isEmpty ? p[1] : "no branch"
                    name =
                        "\(p[0].isEmpty ? "Unknown project" : folders[(p[0] as NSString).lastPathComponent]?.count == 1 ? (p[0] as NSString).lastPathComponent : (p[0] as NSString).abbreviatingWithTildeInPath): \(branch)"
                }
                if g == .client { name = AgentClient(rawValue: name)?.name ?? name }
                return UsageGroup(
                    name: name, requests: $0["n"], input: $0["i"], cacheWrite: $0["w"],
                    cacheRead: $0["r"], output: $0["o"], cost: $0["c"])
            }
        }
    }

    public enum UsageMetric: String, CaseIterable, Sendable {
        case cost = "Cost"
        case output = "Output tokens"
        case total = "All tokens"
    }

    public func usageSeries(since: Date, bucket: TimeInterval, metric: UsageMetric) throws -> [UsagePoint] {
        let value =
            switch metric {
            case .cost: "SUM(cost)"
            case .output: "SUM(output)"
            case .total: "SUM(input + cache_write + cache_read + output)"
            }
        // Buckets align to local time so a daily bar is a local day.
        let shift = Double(TimeZone.current.secondsFromGMT())
        // A day's length changes with the clocks, so days are left to the calendar.
        let start =
            bucket >= 86400
            ? "CAST(strftime('%s', ts, 'unixepoch', 'localtime', 'start of day', 'utc') AS REAL) + 0 * (? + ? + ? + ?)"
            : "CAST((ts + ?) / ? AS INTEGER) * ? - ?"
        return try pool.read { db in
            try Row.fetchAll(
                db,
                sql: """
                    SELECT \(start) b, model, \(value) v
                    FROM usage WHERE ts >= ? GROUP BY b, model ORDER BY b
                    """, arguments: [shift, bucket, bucket, shift, since.timeIntervalSince1970]
            ).compactMap { r in
                guard let v: Double = r["v"] else { return nil }
                return UsagePoint(ts: Date(timeIntervalSince1970: r["b"]), series: r["model"], value: v)
            }
        }
    }

    /// Prompt size of each main-thread request: the context window filling and compacting.
    public func contextSeries(session: String) throws -> [UsagePoint] {
        try pool.read { db in
            try Row.fetchAll(
                db,
                sql: """
                    SELECT ts, input + cache_write + cache_read + output v FROM usage
                    WHERE session = ? AND agent = '' ORDER BY ts DESC LIMIT 800
                    """, arguments: [session]
            ).reversed().map {
                UsagePoint(ts: Date(timeIntervalSince1970: $0["ts"]), series: "Context", value: $0["v"])
            }
        }
    }

    public struct Totals: Sendable, Equatable {
        public var cost = 0.0, tokens = 0, output = 0, toolCalls = 0, toolErrors = 0
        public init() {}
    }

    public func totals(since: Date) throws -> Totals {
        try pool.read { db in
            var t = Totals()
            let s = since.timeIntervalSince1970
            if let r = try Row.fetchOne(
                db, sql: "SELECT SUM(cost) c, SUM(input + cache_write + cache_read + output) t, SUM(output) o FROM usage WHERE ts >= ?",
                arguments: [s])
            {
                t.cost = r["c"] ?? 0
                t.tokens = r["t"] ?? 0
                t.output = r["o"] ?? 0
            }
            if let r = try Row.fetchOne(
                db, sql: "SELECT COUNT(*) n, SUM(status = 'error') e FROM events WHERE kind = 'tool' AND copied = 0 AND ts >= ?",
                arguments: [s])
            {
                t.toolCalls = r["n"]
                t.toolErrors = r["e"] ?? 0
            }
            return t
        }
    }

    // MARK: Resource samples

    /// `values` is keyed by session id, or "all" for every agent process together.
    public func record(ts: Date, values: [String: (cpu: Double, memory: Double, watts: Double)]) throws {
        try pool.write { db in
            for (k, v) in values {
                try db.execute(
                    sql: "INSERT OR REPLACE INTO samples VALUES (?,?,?,?,?)",
                    arguments: [k, ts.timeIntervalSince1970, v.cpu, v.memory, v.watts])
            }
        }
    }

    public func pruneSamples(olderThan date: Date) throws {
        try pool.write {
            try $0.execute(sql: "DELETE FROM samples WHERE ts < ?", arguments: [date.timeIntervalSince1970])
        }
    }

    public func samples(key: String, since: Date, points: Int = 240) throws -> [ResourceSample] {
        try pool.read { db in
            // Readings may start long after the range does, and the detail follows what there is.
            let first = try Double.fetchOne(db, sql: "SELECT MIN(ts) FROM samples WHERE key = ?", arguments: [key]) ?? 0
            let bucket = max(5, (Date().timeIntervalSince1970 - max(first, since.timeIntervalSince1970)) / Double(points))
            return try Row.fetchAll(
                db,
                sql: """
                    SELECT AVG(ts) t, AVG(cpu) c, AVG(memory) m, AVG(watts) w FROM samples
                    WHERE key = ? AND ts >= ? GROUP BY CAST(ts / ? AS INTEGER) ORDER BY t
                    """, arguments: [key, since.timeIntervalSince1970, bucket]
            ).map {
                ResourceSample(
                    ts: Date(timeIntervalSince1970: $0["t"]), cpu: $0["c"], memory: $0["m"], watts: $0["w"])
            }
        }
    }
}
