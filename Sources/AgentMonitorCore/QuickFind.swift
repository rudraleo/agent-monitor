import Foundation

/// Matching for the command palette. Every typed word must appear; matches in the title,
/// and at the start of a word, come first. Ties keep the order given.
public enum QuickFind {
    public static func score(_ query: String, title: String, detail: String = "") -> Int? {
        func fold(_ s: String) -> String { s.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil) }
        let title = fold(title)
        let detail = fold(detail)
        var total = 0
        for word in fold(query).split(whereSeparator: \.isWhitespace) {
            if title.hasPrefix(word) {
                total += 4
            } else if title.contains(" " + word) {
                total += 3
            } else if title.contains(word) {
                total += 2
            } else if detail.contains(word) {
                total += 1
            } else {
                return nil
            }
        }
        return total
    }

    public static func rank<T>(_ items: [T], query: String, title: (T) -> String, detail: (T) -> String) -> [T] {
        items.enumerated()
            .compactMap { i, item in score(query, title: title(item), detail: detail(item)).map { (i, $0, item) } }
            .sorted { ($1.1, $0.0) < ($0.1, $1.0) }.map(\.2)
    }
}
