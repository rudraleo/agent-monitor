import Foundation
import GRDB

/// An amount the user means to stay under, for everything or for one project or agent.
/// It warns; it never stops an agent.
public struct Budget: Codable, Identifiable, Equatable, Hashable, Sendable {
    public enum Period: String, Codable, CaseIterable, Sendable {
        case day, week, month
        public var label: String {
            switch self {
            case .day: "Daily"
            case .week: "Weekly"
            case .month: "Monthly"
            }
        }
        var noun: String { self == .day ? "today" : self == .week ? "this week" : "this month" }
    }
    public var id = UUID()
    public var period = Period.month
    public var amount = 100.0
    /// A project's folder, or empty for every project.
    public var project = ""
    public var client: AgentClient?
    /// Whether usage covered by a plan counts too, at API prices.
    public var countsPlan = true
    public init() {}

    public var name: String {
        let what = [client?.name, project.isEmpty ? nil : (project as NSString).lastPathComponent].compactMap { $0 }
        return what.isEmpty ? "Everything" : what.joined(separator: " in ")
    }

    public func interval(_ now: Date, _ calendar: Calendar = .current) -> DateInterval {
        calendar.dateInterval(of: period == .day ? .day : period == .week ? .weekOfYear : .month, for: now)
            ?? DateInterval(start: now, duration: 86400)
    }
}

public struct BudgetState: Identifiable, Equatable, Sendable {
    public var id: UUID { budget.id }
    public var budget: Budget
    public var spent: Double
    /// What the period comes to if the last seven days' pace goes on.
    public var projected: Double
    public var period: DateInterval
    public var fraction: Double { budget.amount > 0 ? spent / budget.amount : 0 }
    public var isOver: Bool { spent >= budget.amount }
    public var willGoOver: Bool { !isOver && projected > budget.amount }
}

/// How much of a plan's allowance is gone, as the agent itself was told by its provider.
public struct PlanLimit: Identifiable, Equatable, Hashable, Sendable {
    public var id: String { "\(client.rawValue):\(name):\(minutes)" }
    public var client: AgentClient
    /// Set when it is for one model or feature only.
    public var name = ""
    public var minutes: Int
    /// 0 to 100, and sometimes more.
    public var used: Double
    public var resets: Date
    public var at: Date

    public init(client: AgentClient, name: String = "", minutes: Int, used: Double, resets: Date, at: Date) {
        (self.client, self.name, self.minutes, self.used, self.resets, self.at) = (client, name, minutes, used, resets, at)
    }

    public var window: String {
        let w =
            minutes % 1440 == 0
            ? (minutes == 1440 ? "1 day" : "\(minutes / 1440) days")
            : minutes % 60 == 0 ? (minutes == 60 ? "1 hour" : "\(minutes / 60) hours") : "\(minutes) minutes"
        return name.isEmpty ? w : "\(name), \(w)"
    }
    /// When it runs out at the pace so far, if that is before it resets.
    public var runsOut: Date? {
        let start = resets.addingTimeInterval(-Double(minutes) * 60)
        let gone = at.timeIntervalSince(start)
        // Too early in the window, a pace means little.
        guard used > 0, used < 100, gone > Double(minutes) * 60 * 0.05 else { return nil }
        let end = at.addingTimeInterval((100 - used) / used * gone)
        return end < resets ? end : nil
    }

    /// From what Claude Code gives a status line command.
    static func claude(_ o: JSON, now: Date) -> [PlanLimit] {
        let r = o.obj("rate_limits")
        return [("five_hour", 300), ("seven_day", 10080)].compactMap { key, minutes in
            let w = r.obj(key)
            guard let used = w["used_percentage"] as? NSNumber, let resets = w["resets_at"] as? NSNumber,
                resets.doubleValue > now.timeIntervalSince1970
            else { return nil }
            return PlanLimit(
                client: .claudeCode, minutes: minutes, used: used.doubleValue, resets: Date(timeIntervalSince1970: resets.doubleValue),
                at: now)
        }
    }

    /// From Codex's session file.
    static func codex(_ r: JSON, ts: Double) -> [PlanLimit] {
        let id = r.str("limit_id")
        let name = id.isEmpty || id == "codex" ? "" : r.str("limit_name").isEmpty ? id : r.str("limit_name")
        return ["primary", "secondary"].compactMap { key in
            let w = r.obj(key)
            guard let used = w["used_percent"] as? NSNumber, w.int("window_minutes") > 0, w.int("resets_at") > 0 else { return nil }
            return PlanLimit(
                client: .codex, name: name, minutes: w.int("window_minutes"), used: used.doubleValue,
                resets: Date(timeIntervalSince1970: Double(w.int("resets_at"))), at: Date(timeIntervalSince1970: ts))
        }
    }

    /// Every open session goes on reporting what its own last request was told, however old. Use only grows until
    /// the window resets, so the highest is the latest. A later reset is a new window, and an earlier one is over.
    func save(_ db: Database) throws {
        try db.execute(
            sql: """
                INSERT INTO limits VALUES (?,?,?,?,?,?) ON CONFLICT DO UPDATE SET used = excluded.used, resets = excluded.resets, ts = excluded.ts
                WHERE excluded.resets > resets + 300 OR (excluded.resets >= resets - 300 AND (excluded.used > used OR (excluded.used = used AND excluded.ts >= ts)))
                """, arguments: [client.rawValue, name, minutes, used, resets.timeIntervalSince1970, at.timeIntervalSince1970])
    }
}

extension Store {
    public func save(_ limits: [PlanLimit]) throws { try pool.write { db in for l in limits { try l.save(db) } } }

    /// Windows that have not reset since they were last reported.
    public func limits(now: Date = Date()) throws -> [PlanLimit] {
        try pool.read { db in
            try Row.fetchAll(
                db, sql: "SELECT * FROM limits WHERE resets > ? ORDER BY client, name, minutes", arguments: [now.timeIntervalSince1970]
            ).compactMap { r in
                AgentClient(rawValue: r["client"]).map {
                    PlanLimit(
                        client: $0, name: r["name"], minutes: r["minutes"], used: r["used"],
                        resets: Date(timeIntervalSince1970: r["resets"]), at: Date(timeIntervalSince1970: r["ts"]))
                }
            }
        }
    }

    public func state(_ b: Budget, planSince: Date?, now: Date = Date(), calendar: Calendar = .current) throws -> BudgetState {
        func cost(_ from: Date) throws -> Double {
            let s = try billing(since: from, planSince: planSince, project: b.project, client: b.client)
            return b.countsPlan ? s.total : s.total - s.subscription
        }
        let period = b.interval(now, calendar)
        let spent = try cost(period.start)
        let week = now.addingTimeInterval(-7 * 86400)
        // From when this agent or project was first used, not the oldest of all.
        let first =
            try pool.read {
                try Double.fetchOne(
                    $0,
                    sql:
                        "SELECT MIN(ts) FROM usage WHERE (?1 = '' OR client = ?1) AND (?2 = '' OR session IN (SELECT id FROM sessions WHERE cwd = ?2))",
                    arguments: [b.client?.rawValue ?? "", b.project])
            } ?? now.timeIntervalSince1970
        // With less than a week of history, the pace is what there is, over a day at least.
        let days = min(7, max(1, (now.timeIntervalSince1970 - first) / 86400))
        let left = max(0, period.end.timeIntervalSince(now)) / 86400
        return BudgetState(budget: b, spent: spent, projected: spent + (try cost(week)) / days * left, period: period)
    }

    public func projects() throws -> [String] {
        try pool.read {
            try String.fetchAll($0, sql: "SELECT cwd FROM sessions WHERE cwd <> '' GROUP BY cwd ORDER BY MAX(last) DESC LIMIT 200")
        }
    }
}
