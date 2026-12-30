import Foundation
import GRDB

/// One thing much of the cost has in common. They overlap, so shares don't add up to 100%.
public struct CostDriver: Identifiable, Sendable, Hashable {
    public enum Kind: String, Sendable, CaseIterable { case context, breaks, subagents, own }
    public var kind: Kind
    public var cost: Double
    public var share: Double
    public var id: Kind { kind }

    public var title: String {
        switch kind {
        case .context: "Long conversations"
        case .breaks: "Coming back after a break"
        case .subagents: "Subagents"
        case .own: "Claude Code's own requests"
        }
    }
    public var detail: String {
        switch kind {
        case .context: "Requests that sent over \(CostDriver.long / 1000)K tokens of context."
        case .breaks: "Requests that saved most of the conversation to the cache again after 5 minutes or more."
        case .subagents: "Requests made by subagents."
        case .own: "Summing up a conversation to compact it, and requests its log leaves out."
        }
    }
    public var tip: String {
        switch kind {
        case .context:
            "Each request sends the whole conversation. Compact it at a good stopping point, or start a new session for a new task."
        case .breaks: "Before a long break, finish the task or compact, so there is less to save again."
        case .subagents: "Give simple tasks to a cheaper model."
        case .own: "Compacting costs more the longer the conversation is."
        }
    }
    static let long = 150_000
}

extension Store {
    /// What stands out in the cost since a date, largest first. Usage without a price is left out.
    public func costDrivers(since: Date) throws -> [CostDriver] {
        try pool.read { db in
            // Each request is compared with the one before it, which may be from before the period.
            guard
                let r = try Row.fetchOne(
                    db,
                    sql: """
                        WITH u AS (
                          SELECT *, LAG(ts) OVER (PARTITION BY session, agent ORDER BY ts) AS before FROM usage
                          WHERE session IN (SELECT DISTINCT session FROM usage WHERE ts >= ?1))
                        SELECT SUM(cost) total,
                          SUM(CASE WHEN agent != ?2 AND input + cache_write + cache_read > ?4 THEN cost END) context,
                          SUM(CASE WHEN agent != ?2 AND ts - before >= 300 AND cache_write > 50000 AND cache_write > cache_read THEN cost END) breaks,
                          SUM(CASE WHEN agent NOT IN ('', ?2, ?3) THEN cost END) subagents,
                          SUM(CASE WHEN agent IN (?2, ?3) THEN cost END) own
                        FROM u WHERE ts >= ?1 AND cost IS NOT NULL
                        """, arguments: [since.timeIntervalSince1970, Unlogged.agent, ClaudeAdapter.sideCalls, CostDriver.long]),
                let total: Double = r["total"], total >= 0.01
            else { return [] }
            return CostDriver.Kind.allCases.compactMap { k in
                let cost: Double = r[k.rawValue] ?? 0
                // Less than this is not worth acting on.
                return cost / total >= 0.03 ? CostDriver(kind: k, cost: cost, share: cost / total) : nil
            }.sorted { $0.cost > $1.cost }
        }
    }
}
