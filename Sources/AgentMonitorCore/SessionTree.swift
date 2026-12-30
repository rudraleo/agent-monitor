import Foundation

/// Puts sessions under the ones they came from.
public enum SessionTree {
    public struct Item: Identifiable, Sendable, Equatable {
        public var id: String { session.id }
        public let session: SessionRow
        public let depth: Int
        public let children: Int
    }

    /// Keeps the order given, but a parent moves up to where its first child would be. A session whose
    /// parent isn't among them stands on its own. What is below a folded one is left out.
    public static func items(_ sessions: [SessionRow], folded: Set<String> = []) -> [Item] {
        let known = Dictionary(sessions.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        /// The parent, unless following parents from here never ends.
        func parent(_ s: SessionRow) -> String? {
            guard let first = s.parent, known[first] != nil else { return nil }
            var seen: Set<String> = [s.id]
            var next: String? = first
            while let n = next, let p = known[n] {
                guard seen.insert(n).inserted else { return nil }
                next = p.parent
            }
            return first
        }
        var children: [String: [SessionRow]] = [:]
        var parents: [String: String] = [:]
        for s in sessions {
            guard let p = parent(s) else { continue }
            parents[s.id] = p
            children[p, default: []].append(s)
        }
        var out: [Item] = []
        var placed: Set<String> = []
        func add(_ s: SessionRow, _ depth: Int) {
            let below = children[s.id] ?? []
            out.append(Item(session: s, depth: depth, children: below.count))
            if !folded.contains(s.id) { for c in below { add(c, depth + 1) } }
        }
        for s in sessions {
            var top = s.id
            while let p = parents[top] { top = p }
            if placed.insert(top).inserted, let t = known[top] { add(t, 0) }
        }
        return out
    }
}
