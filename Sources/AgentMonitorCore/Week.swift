import Foundation
import GRDB

/// The last whole week, next to the one before it.
public struct WeekSummary: Sendable, Equatable {
    public var start: Date
    public var cost = 0.0
    public var before = 0.0
    public var sessions = 0
    public var calls = 0
    public var failed = 0
    public var projects: [(name: String, cost: Double)] = []

    public static func == (a: WeekSummary, b: WeekSummary) -> Bool { a.start == b.start && a.cost == b.cost && a.sessions == b.sessions }

    private static func money(_ v: Double) -> String {
        v.formatted(.currency(code: "USD").locale(Locale(identifier: "en_US")).precision(.fractionLength(v < 100 ? 2 : 0)))
    }

    public var title: String { "Last week your agents used \(Self.money(cost))" }
    /// The first line has no names in it, so it can go anywhere. The second names projects.
    public var body: String {
        var change = "None the week before."
        if before >= 0.01 {
            let d = (cost - before) / before
            change =
                abs(d) < 0.01
                ? "About the same as the week before."
                : "\(abs(d).formatted(.percent.precision(.fractionLength(0)))) \(d > 0 ? "more" : "less") than the week before."
        }
        let first =
            "\(change) \(sessions == 1 ? "1 session" : "\(sessions.formatted()) sessions") and \(calls == 1 ? "1 tool call" : "\(calls.formatted()) tool calls"), \(failed.formatted()) failed. At API list prices."
        return projects.isEmpty
            ? first : first + "\nMost of it: " + projects.map { "\($0.name) \(Self.money($0.cost))" }.joined(separator: ", ")
    }
}

extension Store {
    /// Nil when nothing was done that week.
    public func lastWeek(now: Date = Date(), calendar: Calendar = .current) throws -> WeekSummary? {
        guard let this = calendar.dateInterval(of: .weekOfYear, for: now)?.start,
            let start = calendar.date(byAdding: .weekOfYear, value: -1, to: this),
            let earlier = calendar.date(byAdding: .weekOfYear, value: -2, to: this)
        else { return nil }
        return try pool.read { db in
            var w = WeekSummary(start: start)
            let range: StatementArguments = [start.timeIntervalSince1970, this.timeIntervalSince1970]
            w.cost = try Double.fetchOne(db, sql: "SELECT SUM(cost) FROM usage WHERE ts >= ? AND ts < ?", arguments: range) ?? 0
            w.before =
                try Double.fetchOne(
                    db, sql: "SELECT SUM(cost) FROM usage WHERE ts >= ? AND ts < ?",
                    arguments: [earlier.timeIntervalSince1970, start.timeIntervalSince1970]) ?? 0
            if let r = try Row.fetchOne(
                db,
                sql: """
                    SELECT COUNT(DISTINCT session) s, COUNT(*) FILTER (WHERE kind = 'tool') n, COUNT(*) FILTER (WHERE kind = 'tool' AND status = 'error') e
                    FROM events WHERE ts >= ? AND ts < ? AND copied = 0
                    """, arguments: range)
            {
                (w.sessions, w.calls, w.failed) = (r["s"], r["n"], r["e"])
            }
            guard w.sessions > 0 else { return nil }
            w.projects = try Row.fetchAll(
                db,
                sql: """
                    SELECT s.cwd, SUM(u.cost) c FROM usage u JOIN sessions s ON s.id = u.session
                    WHERE u.ts >= ? AND u.ts < ? AND s.cwd != '' GROUP BY s.cwd HAVING c >= 0.01 ORDER BY c DESC LIMIT 3
                    """, arguments: range
            ).map { (($0["cwd"] as String as NSString).lastPathComponent, $0["c"]) }
            return w
        }
    }
}
