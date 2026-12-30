import Foundation
import GRDB

/// One prompt and everything the agent did for it, up to the next one.
public struct PromptCost: Identifiable, Sendable, Hashable {
    public var id: Int64
    public var session: String
    public var sessionTitle: String
    public var client: AgentClient
    public var text: String
    public var at: Date
    /// From the prompt to the last thing done for it. Waiting for a permission is part of it.
    public var seconds: Double
    public var calls: Int
    public var tokens: Int
    public var cost: Double?
}

extension Store {
    /// Prompts a person wrote. Agents also store notices as prompts, such as a background task that ended;
    /// what follows those still belongs to the prompt before.
    private static let written = """
        NOT (preview GLOB '<task-notification*' OR preview GLOB '<bash-*' OR preview GLOB '<local-command*' OR preview GLOB '<system-reminder*'
          OR preview GLOB '[[]Request interrupted*')
        """

    /// Most expensive first. Subagents' work counts for the prompt during which it was done.
    public func prompts(since: Date, session: String? = nil, limit: Int = 200) throws -> [PromptCost] {
        try pool.read { db in
            try Row.fetchAll(
                db,
                sql: """
                    WITH p AS (
                      SELECT id, session, ts, title, preview, COALESCE(LEAD(ts) OVER (PARTITION BY session ORDER BY ts, id), 1e12) until
                      FROM events WHERE kind = 'prompt' AND agent = '' AND copied = 0 AND ts >= ?1 AND (?2 IS NULL OR session = ?2) AND \(Self.written)),
                    c AS (
                      SELECT p.*, (SELECT SUM(u.cost) FROM usage u WHERE u.session = p.session AND u.ts >= p.ts AND u.ts < p.until AND u.agent != '\(Unlogged.agent)') cost FROM p)
                    SELECT c.*, s.title stitle, s.client,
                      (SELECT SUM(input + cache_write + cache_read + output) FROM usage u WHERE u.session = c.session AND u.ts >= c.ts AND u.ts < c.until AND u.agent != '\(Unlogged.agent)') tokens,
                      (SELECT COUNT(*) FROM events e WHERE e.session = c.session AND e.ts >= c.ts AND e.ts < c.until AND e.kind = 'tool' AND e.copied = 0) calls,
                      (SELECT MAX(e.ts + COALESCE(e.duration_ms, 0) / 1000.0) FROM events e WHERE e.session = c.session AND e.ts >= c.ts AND e.ts < c.until) done
                    FROM c JOIN sessions s ON s.id = c.session ORDER BY c.cost DESC, c.ts DESC LIMIT ?3
                    """, arguments: [since.timeIntervalSince1970, session, limit]
            ).compactMap { r in
                guard let client = AgentClient(rawValue: r["client"]) else { return nil }
                let title: String = r["title"]
                let preview: String = r["preview"]
                let ts: Double = r["ts"]
                let done: Double = r["done"] ?? ts
                let isCommand = preview.hasPrefix("<command-")
                let isPassedOn = preview.hasPrefix("<wake ") || preview.hasPrefix("<relay")
                // The words are inside tags when they came through a project.
                let text = isCommand ? Self.command(preview) : isPassedOn ? Parse.claudeTitle(preview) : title
                return PromptCost(
                    id: r["id"], session: r["session"], sessionTitle: r["stitle"], client: client,
                    text: text.isEmpty ? isPassedOn ? "Message from a project" : "No text" : text,
                    at: Date(timeIntervalSince1970: ts), seconds: max(0, min(done, r["until"]) - ts), calls: r["calls"],
                    tokens: r["tokens"] ?? 0, cost: r["cost"])
            }
        }
    }

    /// "/review main" from the tags Claude Code puts around a slash command.
    static func command(_ s: String) -> String {
        func part(_ tag: String) -> String {
            guard let a = s.range(of: "<\(tag)>"), let b = s.range(of: "</\(tag)>", range: a.upperBound..<s.endIndex) else { return "" }
            return s[a.upperBound..<b.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let line = Parse.oneLine([part("command-name"), part("command-args")].filter { !$0.isEmpty }.joined(separator: " "))
        return line.isEmpty ? "A command" : line
    }
}
