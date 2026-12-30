import Foundation
import GRDB

/// What a person adds to a session: a pin, tags and a note. Kept apart from what agents write, so reading a file again leaves it alone.
public struct SessionMark: Sendable, Hashable {
    public var pinned = false
    public var tags: [String] = []
    public var note = ""
    public init(pinned: Bool = false, tags: [String] = [], note: String = "") { (self.pinned, self.tags, self.note) = (pinned, tags, note) }

    /// Tags typed with commas between them, each once.
    public static func tags(_ text: String) -> [String] {
        var seen: Set<String> = []
        return Array(
            text.split(whereSeparator: { $0 == "," || $0.isNewline }).map { String($0.trimmingCharacters(in: .whitespaces).prefix(40)) }
                .filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }.prefix(20))
    }
    var isEmpty: Bool { !pinned && tags.isEmpty && note.isEmpty }
}

extension Store {
    public func setMark(_ m: SessionMark, session: String) throws {
        try pool.write { db in
            if m.isEmpty {
                try db.execute(sql: "DELETE FROM marks WHERE session = ?", arguments: [session])
                return
            }
            try db.execute(
                sql: "INSERT OR REPLACE INTO marks VALUES (?,?,?,?)",
                arguments: [session, m.pinned, m.tags.joined(separator: ","), String(m.note.prefix(20_000))])
        }
    }
}
