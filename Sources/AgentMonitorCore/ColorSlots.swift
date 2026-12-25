import Foundation

public struct ModelUse: Sendable {
    public var model: String
    public var requests: Int
    public var last: Date
}

/// Gives each model a fixed colour position. A model keeps its position until it falls out
/// of the most recently used ones, so a filter or a change in ranking never recolours it.
public enum ColorSlots {
    public static func assign(existing: [String], uses: [ModelUse], count: Int) -> [String] {
        let held = Set(existing)
        // Compared by day, with holders first, so models used on the same day do not swap.
        let recent = uses.filter { !$0.model.isEmpty }.sorted {
            let (a, b) = (floor($0.last.timeIntervalSince1970 / 86400), floor($1.last.timeIntervalSince1970 / 86400))
            if a != b { return a > b }
            if held.contains($0.model) != held.contains($1.model) { return held.contains($0.model) }
            return ($0.requests, $1.model) > ($1.requests, $0.model)
        }.prefix(count)
        let keep = Set(recent.map(\.model))
        var slots = (0..<count).map { $0 < existing.count && keep.contains(existing[$0]) ? existing[$0] : "" }
        for u in recent.sorted(by: { ($0.requests, $1.model) > ($1.requests, $0.model) }) where !slots.contains(u.model) {
            if let free = slots.firstIndex(of: "") { slots[free] = u.model }
        }
        return slots
    }
}
