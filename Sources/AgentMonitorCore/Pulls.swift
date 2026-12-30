import Foundation
import GRDB

/// A pull request that Claude Code linked to a session.
public struct PullRequest: Identifiable, Sendable, Hashable {
    public var id: String { session + url }
    public var url: String
    public var name: String
    public var at: Date
    public var session = ""
    /// The work that led to it: everything in the session since the pull request before it.
    public var cost: Double?
    /// Only an ordinary web address is opened.
    public var link: URL? { URL(string: url).flatMap { $0.scheme == "https" ? $0 : nil } }
}

enum Pulls {
    /// Claude Code repeats the link all through a session. The first one says when it was opened.
    static func save(_ o: JSON, session: String, path: String, ts: Double, _ db: Database) throws {
        guard !o.str("prUrl").isEmpty else { return }
        try db.cachedStatement(
            sql: "INSERT INTO pulls VALUES (?,?,?,?,?) ON CONFLICT DO UPDATE SET ts = MIN(ts, excluded.ts), path = excluded.path"
        )
        .execute(arguments: [session, o.str("prUrl"), "\(o.str("prRepository")) #\(o.int("prNumber"))", ts, path])
    }

    /// Claude Code goes on repeating the last link whatever the work is about, so nothing says what later work was for.
    static let work = """
        (SELECT SUM(u.cost) FROM usage u WHERE u.session = p.session AND u.ts <= p.ts
          AND u.ts > COALESCE((SELECT MAX(o.ts) FROM pulls o WHERE o.session = p.session AND o.ts < p.ts), 0))
        """
}

extension Store {
    /// In the order they were opened.
    public func pulls(session: String? = nil, since: Date = .distantPast) throws -> [PullRequest] {
        try pool.read { db in
            try Row.fetchAll(
                db, sql: "SELECT p.*, \(Pulls.work) cost FROM pulls p WHERE p.ts >= ?1 AND (?2 IS NULL OR p.session = ?2) ORDER BY p.ts",
                arguments: [since.timeIntervalSince1970, session]
            ).map {
                PullRequest(
                    url: $0["url"], name: $0["name"], at: Date(timeIntervalSince1970: $0["ts"]), session: $0["session"], cost: $0["cost"])
            }
        }
    }

    /// What a session has cost since its last pull request was opened.
    public func costAfterPulls(session: String) throws -> Double {
        try pool.read {
            try Double.fetchOne(
                $0, sql: "SELECT SUM(cost) FROM usage WHERE session = ?1 AND ts > (SELECT MAX(ts) FROM pulls WHERE session = ?1)",
                arguments: [session]) ?? 0
        }
    }
}
