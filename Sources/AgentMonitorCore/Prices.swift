import Foundation
import GRDB

extension String {
    /// Whether all of it matches a pattern, line breaks included.
    func isWhole(_ pattern: String) -> Bool { range(of: "\\A(?:\(pattern))\\z", options: .regularExpression) != nil }
}

/// USD per million tokens, set by the user for one model.
public struct Price: Codable, Hashable, Sendable {
    public var input, write, read, output: Double
    public init(input: Double, write: Double, read: Double, output: Double) {
        (self.input, self.write, self.read, self.output) = (input, write, read, output)
    }
    public var isValid: Bool { [input, write, read, output].allSatisfy { $0.isFinite && (0...10_000).contains($0) } }
}

public struct ModelPrice: Identifiable, Sendable, Hashable {
    public var id: String { model }
    public var model: String
    public var requests: Int
    /// What the app knows: a published price. Nil when there is none.
    public var published: Price?
    public var custom: Price?
    /// The agent wrote down what each request cost, so no price is needed.
    public var recordsOwnCost: Bool
}

extension Store {
    /// A set price beats the published one, and beats what an agent recorded.
    static let customCost = "(SELECT (?8 * p.input + ?9 * p.write + ?10 * p.read + ?11 * p.output) / 1e6 FROM prices p WHERE p.model = ?7)"

    public func prices() throws -> [ModelPrice] {
        try pool.read { db in
            let custom = Dictionary(
                uniqueKeysWithValues: try Row.fetchAll(db, sql: "SELECT * FROM prices").map {
                    ($0["model"] as String, Price(input: $0["input"], write: $0["write"], read: $0["read"], output: $0["output"]))
                })
            return try Row.fetchAll(
                db,
                sql:
                    "SELECT model, COUNT(*) FILTER (WHERE agent != '\(Unlogged.agent)') n, COUNT(listed) l FROM usage GROUP BY model ORDER BY n DESC"
            ).map { r in
                let m: String = r["model"]
                let known = Pricing.published(m)
                return ModelPrice(
                    model: m, requests: r["n"], published: known, custom: custom[m], recordsOwnCost: known == nil && r["l"] as Int > 0)
            }
        }
    }

    /// Changes what a model costs, past requests included. Nil goes back to the published price.
    public func setPrice(_ p: Price?, for model: String) throws {
        if let p, !p.isValid { throw ToolError("Prices must be between $0 and $10,000 per million tokens.") }
        try pool.write { db in
            if let p {
                try db.execute(
                    sql: "INSERT OR REPLACE INTO prices VALUES (?,?,?,?,?)", arguments: [model, p.input, p.write, p.read, p.output])
                try db.execute(
                    sql: "UPDATE usage SET cost = (input * ? + cache_write * ? + cache_read * ? + output * ?) / 1e6 WHERE model = ?",
                    arguments: [p.input, p.write, p.read, p.output, model])
            } else {
                try db.execute(sql: "DELETE FROM prices WHERE model = ?", arguments: [model])
                try db.execute(sql: "UPDATE usage SET cost = listed WHERE model = ?", arguments: [model])
            }
        }
    }

    /// Gives a cost to usage saved before its model had a published price.
    func fillPrices() throws {
        let missing = try pool.read { try String.fetchAll($0, sql: "SELECT DISTINCT model FROM usage WHERE listed IS NULL") }
        for m in missing where Pricing.published(m) != nil {
            try pool.write { db in
                let custom = try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM prices WHERE model = ?)", arguments: [m]) ?? false
                for r in try Row.fetchAll(db, sql: "SELECT rowid, * FROM usage WHERE model = ? AND listed IS NULL", arguments: [m]) {
                    let long: Int = r["write1h"]
                    let write: Int = r["cache_write"]
                    let cost = Pricing.cost(
                        model: m, input: r["input"], write5m: write - long, write1h: long, read: r["cache_read"], output: r["output"],
                        // What Copilot adds up for a whole session has the model at the end of its id.
                        summed: r["agent"] == Unlogged.agent
                            || r["client"] == AgentClient.copilotCLI.rawValue && (r["msg_id"] as String).hasSuffix(":" + m))
                    try db.execute(
                        sql: "UPDATE usage SET listed = ?1, cost = CASE WHEN ?2 THEN cost ELSE ?1 END WHERE rowid = ?3",
                        arguments: [cost, custom, r["rowid"] as Int64])
                }
            }
        }
    }
}
