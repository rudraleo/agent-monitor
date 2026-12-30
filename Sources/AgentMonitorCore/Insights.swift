import Foundation
import GRDB

/// Tool calls in one hour of the week. `weekday` is 0 for Sunday.
public struct BusyHour: Sendable, Hashable {
    public var weekday: Int, hour: Int, calls: Int
}

public struct ToolStep: Sendable, Hashable {
    public var tool: String, calls: Int
}

/// Subagents started close together, which is how agents hand out work.
public struct SubagentBatch: Identifiable, Sendable {
    public var agents: [SubagentRow]
    public var id: Date { start }
    public var start: Date { agents.map(\.started).min() ?? .distantPast }
    public var end: Date { agents.map(\.last).max() ?? .distantPast }

    /// The most that were running at the same moment.
    public var atOnce: Int {
        agents.map { a in agents.count { $0.started <= a.started && $0.last >= a.started } }.max() ?? 0
    }

    /// Newest batch first; a quiet gap of half an hour starts a new one.
    public static func split(_ agents: [SubagentRow], gap: TimeInterval = 1800) -> [SubagentBatch] {
        var out: [SubagentBatch] = []
        var end = Date.distantPast
        for a in agents.sorted(by: { ($0.started, $0.id) < ($1.started, $1.id) }) {
            if out.isEmpty || a.started.timeIntervalSince(end) > gap {
                out.append(SubagentBatch(agents: []))
                end = .distantPast
            }
            out[out.count - 1].agents.append(a)
            end = max(end, a.last)
        }
        return out.reversed()
    }
}

/// One part of the health score, with the numbers behind it.
public struct HealthCheck: Identifiable, Sendable, Hashable {
    public var id: String { name }
    public var name: String
    /// 0 to 100, higher is better.
    public var score: Int
    public var reason: String
}

public enum Health {
    public struct Facts: Sendable {
        public var calls = 0, failed = 0, requests = 0, apiErrors = 0, input = 0, cached = 0
        public init() {}
    }

    /// Parts with nothing to measure are left out rather than counted as perfect.
    public static func checks(_ f: Facts, open: [SessionRow], unseen: Int, now: Date = Date()) -> [HealthCheck] {
        func percent(_ v: Double) -> String { v.formatted(.percent.precision(.fractionLength(0...1))) }
        func clamp(_ v: Double) -> Int { Int(min(100, max(0, v)).rounded()) }
        var out: [HealthCheck] = []
        if f.calls > 0 {
            let rate = Double(f.failed) / Double(f.calls)
            out.append(
                HealthCheck(
                    name: "Tool calls", score: clamp(100 - rate * 500),
                    reason: "\(percent(rate)) of \(f.calls.formatted()) calls failed. 20% or more scores 0."))
        }
        if f.requests > 0 {
            let rate = Double(f.apiErrors) / Double(f.requests + f.apiErrors)
            out.append(
                HealthCheck(
                    name: "API requests", score: clamp(100 - rate * 1000),
                    reason: "\(f.apiErrors.formatted()) errors in \((f.requests + f.apiErrors).formatted()) requests. 10% or more scores 0."
                ))
        }
        if f.input + f.cached > 0 {
            let share = Double(f.cached) / Double(f.input + f.cached)
            out.append(
                HealthCheck(
                    name: "Cache use", score: clamp(share * 100),
                    reason: "\(percent(share)) of what agents read came from cache, which costs far less."))
        }
        // Sessions left alone are not about to run out.
        if let s = open.filter({ $0.contextLimit > 0 && now.timeIntervalSince($0.lastActivity) < 3600 }).max(by: {
            $0.contextFraction < $1.contextFraction
        }) {
            out.append(
                HealthCheck(
                    name: "Room in context", score: clamp((1 - s.contextFraction) / 0.3 * 100),
                    reason: "The fullest active session is at \(percent(s.contextFraction)). Under 70% scores 100."))
        }
        out.append(
            HealthCheck(
                name: "Alerts", score: clamp(100 - Double(unseen) * 20),
                reason: unseen == 0 ? "None waiting." : "\(unseen) not seen yet. Each takes off 20."))
        return out
    }

    public static func score(_ checks: [HealthCheck]) -> Int {
        checks.isEmpty ? 100 : checks.reduce(0) { $0 + $1.score } / checks.count
    }
}

extension Store {
    public func busyHours(since: Date) throws -> [BusyHour] {
        try pool.read {
            try Row.fetchAll(
                $0,
                sql: """
                    SELECT CAST(strftime('%w', ts, 'unixepoch', 'localtime') AS INTEGER) d,
                           CAST(strftime('%H', ts, 'unixepoch', 'localtime') AS INTEGER) h, COUNT(*) n
                    FROM events WHERE kind = 'tool' AND copied = 0 AND ts >= ? GROUP BY d, h
                    """, arguments: [since.timeIntervalSince1970]
            ).map { BusyHour(weekday: $0["d"], hour: $0["h"], calls: $0["n"]) }
        }
    }

    public func healthFacts(since: Date) throws -> Health.Facts {
        try pool.read { db in
            var f = Health.Facts()
            let t = since.timeIntervalSince1970
            if let r = try Row.fetchOne(
                db,
                sql: """
                    SELECT SUM(kind = 'tool') c, SUM(kind = 'tool' AND status = 'error') e, SUM(kind = 'error') a
                    FROM events WHERE copied = 0 AND ts >= ?
                    """, arguments: [t])
            {
                f.calls = r["c"] ?? 0
                f.failed = r["e"] ?? 0
                f.apiErrors = r["a"] ?? 0
            }
            if let r = try Row.fetchOne(
                db,
                sql:
                    "SELECT COUNT(*) FILTER (WHERE agent != '\(Unlogged.agent)') n, SUM(input + cache_write) i, SUM(cache_read) r FROM usage WHERE ts >= ?",
                arguments: [t])
            {
                f.requests = r["n"]
                f.input = r["i"] ?? 0
                f.cached = r["r"] ?? 0
            }
            return f
        }
    }

    /// What the same agent called just before and just after each call of `tool`.
    public func neighbours(of tool: String, since: Date, session: String? = nil) throws -> (before: [ToolStep], after: [ToolStep]) {
        try pool.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                    WITH t AS (SELECT tool, LAG(tool) OVER w a, LEAD(tool) OVER w b FROM events
                      WHERE kind = 'tool' AND copied = 0 AND ts >= ?1 AND (?2 IS NULL OR session = ?2)
                      WINDOW w AS (PARTITION BY session, agent ORDER BY ts, id))
                    SELECT 0 AS side, a AS other, COUNT(*) n FROM t WHERE tool = ?3 AND a IS NOT NULL GROUP BY a
                    UNION ALL SELECT 1, b, COUNT(*) FROM t WHERE tool = ?3 AND b IS NOT NULL GROUP BY b ORDER BY n DESC
                    """, arguments: [since.timeIntervalSince1970, session, tool])
            func side(_ i: Int) -> [ToolStep] { rows.filter { $0["side"] == i }.map { ToolStep(tool: $0["other"], calls: $0["n"]) } }
            return (side(0), side(1))
        }
    }

    /// The tools a session's subagents used, together.
    public func subagentTools(session: String) throws -> [ToolStep] {
        try pool.read {
            try Row.fetchAll(
                $0,
                sql:
                    "SELECT tool, COUNT(*) n FROM events WHERE session = ? AND agent != '' AND kind = 'tool' GROUP BY tool ORDER BY n DESC",
                arguments: [session]
            )
            .map { ToolStep(tool: $0["tool"], calls: $0["n"]) }
        }
    }
}
