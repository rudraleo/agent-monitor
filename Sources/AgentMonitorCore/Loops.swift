import Foundation
import GRDB

/// A sign that a session is going round in circles.
public struct LoopSign: Sendable, Equatable {
    public var count: Int
    /// The call or file it keeps coming back to.
    public var what: String
    public var isEdit = false
}

extension Store {
    /// The worst repeat in each session: the same call failing again and again, or one file edited over and over while calls fail.
    public func loops(since: Date) throws -> [String: LoopSign] {
        try pool.read { db in
            let from = since.timeIntervalSince1970
            var out: [String: LoopSign] = [:]
            for r in try Row.fetchAll(
                db,
                sql: """
                    SELECT session, MAX(title) title, COUNT(*) n FROM events WHERE ts >= ? AND copied = 0 AND kind = 'tool' AND status = 'error'
                    GROUP BY session, tool, preview HAVING n > 1 ORDER BY n
                    """, arguments: [from])
            { out[r["session"]] = LoopSign(count: r["n"], what: r["title"]) }
            let tools = Self.editTools.map { "'\($0)'" }.joined(separator: ",")
            for r in try Row.fetchAll(
                db,
                sql: """
                    SELECT e.session, e.title, COUNT(*) n, (SELECT COUNT(*) FROM events f WHERE f.session = e.session AND f.ts >= ?1 AND f.copied = 0 AND f.kind = 'tool' AND f.status = 'error') bad
                    FROM events e WHERE e.ts >= ?1 AND e.copied = 0 AND e.kind = 'tool' AND e.status = 'ok' AND e.title != '' AND lower(e.tool) IN (\(tools))
                    GROUP BY e.session, e.title HAVING n > 3 ORDER BY n
                    """, arguments: [from])
            {
                // Editing one file often is ordinary work, so it takes twice as many, and failures as well.
                let n = min((r["n"] as Int) / 2, r["bad"] as Int)
                if n > out[r["session"]]?.count ?? 1 { out[r["session"]] = LoopSign(count: n, what: r["title"], isEdit: true) }
            }
            return out
        }
    }
}

public enum Clash {
    /// Pairs of sessions working in the same folder at the same time, where each can overwrite the other's changes.
    public static func pairs(_ sessions: [SessionRow]) -> [(SessionRow, SessionRow)] {
        let busy = sessions.filter { $0.status == .working && $0.machine.isEmpty && !$0.cwd.isEmpty && !$0.inProject && $0.cwd != home }
        return Dictionary(grouping: busy) { ($0.cwd as NSString).standardizingPath }.values.flatMap { g -> [(SessionRow, SessionRow)] in
            let s = g.sorted { $0.id < $1.id }
            return s.indices.dropFirst().map { (s[$0 - 1], s[$0]) }
        }
    }
}
