import Foundation
import GRDB

/// A transcript file found on disk. `agent` is empty for the main thread.
struct SourceFile {
    var client: AgentClient
    var path: String
    var nativeID: String
    var agent = ""
    var agentType = ""
    var agentDescription = ""
    /// The id of the other computer this was copied from, or empty.
    var machine: String {
        guard let r = path.range(of: "/machines/") else { return "" }
        return UUID(uuidString: String(path[r.upperBound...].prefix(36)))?.uuidString ?? ""
    }
    var session: String { "\(client.rawValue):\(nativeID)" }
}

/// Writes parsed records inside the same transaction that advances the file offset.
struct Writer {
    let db: Database
    let file: SourceFile
    /// Set for agents whose long text is kept while reading.
    var long: LongText?
    final class LongText { var bodies: [Int64: Archive.Body] = [:] }
    /// Until when this session's history was deleted. What is older is not stored again.
    let deletedUntil: Double?

    init(db: Database, file: SourceFile, long: LongText? = nil) throws {
        (self.db, self.file, self.long) = (db, file, long)
        deletedUntil = try Double.fetchOne(db, sql: "SELECT until FROM deleted WHERE session = ?", arguments: [file.session])
    }
    func isDeleted(_ ts: Double) -> Bool { deletedUntil.map { ts <= $0 } ?? false }

    static func clip(_ s: String, _ max: Int = 1500) -> String {
        s.utf8.count <= max ? s : String(s.prefix(max)) + "…"
    }

    /// The start of a text with secrets hidden before it is cut, so none is left half shown.
    static func safe(_ s: String, _ max: Int = 1500) -> String {
        let start = s.utf8.count > 6000 ? String(s.prefix(6000)) : s
        let m = Redact.text(start)
        // When a long key was most of the start, more is needed, or this would not count as shortened.
        return clip(start.utf8.count < s.utf8.count && m.utf8.count <= max ? Redact.text(s) : m, max)
    }

    static func isClipped(_ s: String) -> Bool { s.utf8.count > 1500 && s.hasSuffix("…") }

    func event(
        _ kind: EventKind, ts: Double, title: String, preview: String = "", tool: String = "",
        callID: String? = nil, status: String = "", durationMS: Int? = nil, line: LineScanner.Line
    ) throws {
        if isDeleted(ts) { return }
        let risk = kind == .tool ? Risk.found(tool: tool, input: preview) : nil
        // The same call can be announced twice; keep the first row and fill in its text.
        // A forked session starts with a copy of its parent's rows, timestamps included. The parent's call may
        // since have been given a later start, so calls are matched by id. Short ids are only unique in one session.
        try db.cachedStatement(
            sql: """
                INSERT INTO events(session, agent, ts, kind, tool, call_id, title, preview, status, duration_ms, path, off, len, risk, risk_what, copied)
                VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11,?12,?13,?14,?15,
                  EXISTS(SELECT 1 FROM events WHERE ts = ?3 AND kind = ?4 AND call_id IS ?6 AND session != ?1 AND copied = 0)
                  OR (length(?6) >= 16 AND EXISTS(SELECT 1 FROM events WHERE kind = 'tool' AND call_id = ?6 AND tool = ?5 AND session != ?1 AND copied = 0))
                  OR (length(?6) >= 16 AND EXISTS(SELECT 1 FROM gone WHERE id = ?6)))
                ON CONFLICT(session, call_id) WHERE call_id IS NOT NULL DO UPDATE SET
                  title = CASE WHEN excluded.title != '' THEN excluded.title ELSE title END,
                  preview = CASE WHEN length(excluded.preview) > length(preview) THEN excluded.preview ELSE preview END,
                  kept = 0, tool = CASE WHEN tool = '' THEN excluded.tool ELSE tool END,
                  risk = CASE WHEN risk = '' THEN excluded.risk ELSE risk END, risk_what = CASE WHEN risk = '' THEN excluded.risk_what ELSE risk_what END,
                  ts = MAX(ts, excluded.ts)
                """
        ).execute(arguments: [
            file.session, file.agent, ts, kind.rawValue, tool, callID, Self.safe(title, 300),
            Self.safe(preview), status, durationMS, file.path, line.offset, long == nil ? line.length : 0,
            risk?.kind.rawValue ?? "", risk.map { Self.safe($0.what, 300) } ?? "",
        ])
        if let long, let callID, preview.utf8.count > 1500 { try keep(long, callID) { $0.input = preview } }
    }

    func finish(
        callID: String, ts: Double, error: Bool, result: String, decision: String = "", isTimed: Bool = true,
        line: LineScanner.Line
    ) throws {
        try db.cachedStatement(
            sql: """
                UPDATE events SET status = ?, result = ?, decision = ?, roff = ?, rlen = ?, kept = 0,
                  duration_ms = CASE WHEN ? THEN MAX(0, CAST((? - ts) * 1000 AS INTEGER)) END
                WHERE session = ? AND call_id = ? AND status = 'running'
                """
        ).execute(arguments: [
            error ? "error" : "ok", Self.safe(result), decision, line.offset, long == nil ? line.length : 0, isTimed, ts,
            file.session, callID,
        ])
        if let long, result.utf8.count > 1500 { try keep(long, callID) { $0.output = result } }
    }

    private func keep(_ long: LongText, _ callID: String, _ set: (inout Archive.Body) -> Void) throws {
        guard
            let r = try Row.fetchOne(
                db, sql: "SELECT id, ts FROM events WHERE session = ? AND call_id = ?", arguments: [file.session, callID])
        else { return }
        var b = long.bodies[r["id"]] ?? Archive.Body(event: r["id"], ts: r["ts"])
        b.ts = r["ts"]
        set(&b)
        long.bodies[b.event] = b
    }

    func usage(
        id: String, ts: Double, model: String, input: Int, write: Int, write1h: Int = 0, read: Int, output: Int,
        thinking: Int, cost: Double?, skill: String = "", server: String = ""
    ) throws {
        if isDeleted(ts) { return }
        // Streaming repeats a message's usage on several rows, and forked sessions
        // copy old rows, so each message counts once, for the oldest session that has it.
        try db.cachedStatement(
            sql: """
                INSERT INTO usage(client, msg_id, session, agent, path, ts, model, input, cache_write, cache_read, output, thinking, cost, listed, write1h, skill, server)
                SELECT ?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11,?12,COALESCE(\(Store.customCost), ?13),?13,?14,?15,?16
                WHERE NOT EXISTS(SELECT 1 FROM gone WHERE id = ?1 || ':' || ?2)
                ON CONFLICT(client, msg_id) DO UPDATE SET
                  output = excluded.output, thinking = excluded.thinking, cost = excluded.cost, listed = excluded.listed
                WHERE excluded.output >= output
                """
        ).execute(arguments: [
            file.client.rawValue, id, file.session, file.agent, file.path, ts, model, input, write,
            read, output, thinking, cost, write1h, skill, server,
        ])
    }

    func save(_ s: FileState) throws {
        guard s.last > 0, !isDeleted(s.last) else { return }
        if file.agent == ClaudeAdapter.sideCalls { return }
        if !file.agent.isEmpty {
            try db.execute(
                sql: """
                    INSERT INTO agents VALUES (?,?,?,?,?,?,?) ON CONFLICT(session, id) DO UPDATE SET
                    type = excluded.type, description = excluded.description,
                    model = excluded.model, started = excluded.started, last = excluded.last
                    """,
                arguments: [
                    file.session, file.agent, file.agentType, file.agentDescription, s.model,
                    s.started, s.last,
                ])
            return
        }
        try db.execute(
            sql: """
                INSERT OR REPLACE INTO sessions VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
                """,
            arguments: [
                file.session, file.client.rawValue, file.nativeID,
                s.title.isEmpty ? "Untitled session" : Self.safe(s.title, 200), s.cwd, s.model,
                s.branch, s.version, s.entrypoint, s.permissionMode, s.effort, s.started, s.last,
                s.contextTokens, s.contextWindow, s.compactions, try JSONEncoder().encode(s.ledger), file.machine,
            ])
    }
}

// MARK: Untyped JSON helpers

typealias JSON = [String: Any]

extension Dictionary where Key == String, Value == Any {
    func str(_ k: String) -> String { self[k] as? String ?? "" }
    func int(_ k: String) -> Int { (self[k] as? NSNumber)?.intValue ?? 0 }
    func bool(_ k: String) -> Bool { (self[k] as? NSNumber)?.boolValue ?? false }
    func obj(_ k: String) -> JSON { self[k] as? JSON ?? [:] }
    func list(_ k: String) -> [JSON] { self[k] as? [JSON] ?? [] }
}

enum Parse {
    static func date(_ s: String) -> Double? {
        let style = Date.ISO8601FormatStyle(includingFractionalSeconds: s.contains("."))
        return (try? style.parse(s))?.timeIntervalSince1970
    }

    static func text(_ any: Any?) -> String {
        if let s = any as? String { return s }
        if let blocks = any as? [JSON] {
            return blocks.map { b in
                switch b.str("type") {
                case "text": b.str("text")
                case "image": "[image]"
                case "content": text([b.obj("content")])
                default: b["text"] as? String ?? (b.str("type").isEmpty ? "" : "[\(b.str("type"))]")
                }
            }.joined(separator: "\n")
        }
        if let any, !(any is NSNull), JSONSerialization.isValidJSONObject(any) { return compact(any) }
        return ""
    }

    static func compact(_ any: Any) -> String {
        guard JSONSerialization.isValidJSONObject(any),
            let d = try? JSONSerialization.data(
                withJSONObject: any, options: [.sortedKeys, .withoutEscapingSlashes])
        else { return "" }
        return String(decoding: d, as: UTF8.self)
    }

    static func size(_ any: Any) -> Int {
        guard JSONSerialization.isValidJSONObject(any) else { return (any as? String)?.utf8.count ?? 0 }
        return (try? JSONSerialization.data(withJSONObject: any).count) ?? 0
    }

    /// The one argument that says what a call is about.
    static func toolTitle(_ input: JSON) -> String {
        let keys = [
            "description", "command", "CommandLine", "file_path", "filePath", "TargetFile", "target_file", "AbsolutePath", "path",
            "pattern", "query", "url", "Url", "skill", "prompt", "toolSummary",
        ]
        for k in keys {
            if let v = input[k] as? String, !v.isEmpty { return oneLine(v) }
        }
        // In the order of the names, as a dictionary has another one each time the app runs.
        return input.sorted { $0.key < $1.key }.compactMap { $0.value as? String }.first { !$0.isEmpty }.map(oneLine) ?? ""
    }

    /// A title from a Claude Code prompt, or nothing if the user did not write it.
    /// Sessions started from a project get the user's words wrapped in `<wake>` and `<message>` tags.
    static func claudeTitle(_ prompt: String) -> String {
        guard prompt.hasPrefix("<") else { return oneLine(prompt) }
        guard prompt.hasPrefix("<wake ") else { return "" }
        // A stored preview can be cut off before the closing tag.
        for m in prompt.matches(of: #/(?s)<message\s([^>]*)>(.*?)(?:</message>|$)/#) where m.1.contains("from=\"human\"") {
            var text = String(m.2)
            for (code, plain) in [("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&#39;", "'"), ("&amp;", "&")] {
                text = text.replacingOccurrences(of: code, with: plain)
            }
            let title = oneLine(text.trimmingCharacters(in: .whitespacesAndNewlines))
            if !title.isEmpty { return title }
        }
        return ""
    }

    static func oneLine(_ s: String) -> String {
        s.prefix(400).split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
    }
}
