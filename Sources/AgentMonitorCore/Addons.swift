import Foundation
import GRDB

/// What the requests cost that Claude Code marks as made for one skill or MCP server. No other agent records this.
public struct AddonCost: Identifiable, Sendable, Hashable {
    public enum Kind: String, Sendable {
        case skill = "Skill"
        case server = "MCP server"
    }
    public var kind: Kind
    public var name: String
    public var requests: Int
    public var cost: Double?
    public var id: String { kind.rawValue + name }
}

extension Store {
    /// Most expensive first. A request can be marked with a skill and a server, and then counts for both.
    public func addons(since: Date) throws -> [AddonCost] {
        try pool.read { db in
            try [AddonCost.Kind.skill, .server].flatMap { k in
                let column = k == .skill ? "skill" : "server"
                return try Row.fetchAll(
                    db, sql: "SELECT \(column) name, COUNT(*) n, SUM(cost) c FROM usage WHERE ts >= ? AND \(column) != '' GROUP BY 1",
                    arguments: [since.timeIntervalSince1970]
                )
                .map { AddonCost(kind: k, name: $0["name"], requests: $0["n"], cost: $0["c"]) }
            }.sorted { ($0.cost ?? 0, $1.name) > ($1.cost ?? 0, $0.name) }
        }
    }
}
