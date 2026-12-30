import Foundation

/// The parts of Markdown that agents write, split into blocks a view can lay out.
public enum Markdown {
    public enum Block: Equatable, Sendable {
        case heading(Int, String)
        case paragraph(String)
        /// `depth` is the nesting level; `marker` is a bullet or a number.
        case item(depth: Int, marker: String, text: String)
        case code(language: String, text: String)
        case quote(String)
        case table(header: [String], rows: [[String]])
        case rule
    }

    public static func blocks(_ text: String) -> [Block] {
        var out: [Block] = []
        var para: [String] = []
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n", omittingEmptySubsequences: false).map(
            String.init)
        func flush() {
            if !para.isEmpty { out.append(.paragraph(para.joined(separator: "\n"))) }
            para = []
        }
        var i = 0
        while i < lines.count {
            let line = lines[i]
            let t = line.trimmingCharacters(in: .whitespaces)
            i += 1
            if t.hasPrefix("```") || t.hasPrefix("~~~") {
                flush()
                let mark = t.prefix { $0 == t.first }
                let indent = line.prefix { $0 == " " }.count
                var code: [String] = []
                while i < lines.count {
                    let c = lines[i].trimmingCharacters(in: .whitespaces)
                    i += 1
                    if c.hasPrefix(mark), c.allSatisfy({ $0 == t.first }) { break }
                    code.append(String(lines[i - 1].dropFirst(min(indent, lines[i - 1].prefix { $0 == " " }.count))))
                }
                let language = t.dropFirst(mark.count).split(separator: " ").first.map(String.init) ?? ""
                out.append(.code(language: language.lowercased(), text: code.joined(separator: "\n")))
            } else if t.isEmpty {
                flush()
            } else if let n = Optional(t.prefix { $0 == "#" }.count), (1...6).contains(n), t.dropFirst(n).first == " " {
                flush()
                out.append(.heading(n, t.dropFirst(n).trimmingCharacters(in: .whitespaces)))
            } else if t.count >= 3, ["-", "*", "_"].contains(t.first), Set(t.filter { $0 != " " }).count == 1,
                t.filter({ $0 != " " }).count >= 3
            {
                flush()
                out.append(.rule)
            } else if t.hasPrefix(">") {
                flush()
                var q = [String(t.dropFirst()).trimmingCharacters(in: .whitespaces)]
                while i < lines.count, lines[i].trimmingCharacters(in: .whitespaces).hasPrefix(">") {
                    q.append(String(lines[i].trimmingCharacters(in: .whitespaces).dropFirst()).trimmingCharacters(in: .whitespaces))
                    i += 1
                }
                out.append(.quote(q.joined(separator: "\n")))
            } else if t.contains("|"), i < lines.count, isDivider(lines[i]) {
                flush()
                let header = cells(t)
                i += 1
                var rows: [[String]] = []
                while i < lines.count, lines[i].contains("|"), !lines[i].trimmingCharacters(in: .whitespaces).isEmpty {
                    let r = cells(lines[i])
                    rows.append((0..<header.count).map { $0 < r.count ? r[$0] : "" })
                    i += 1
                }
                out.append(.table(header: header, rows: rows))
            } else if let (marker, rest) = item(t) {
                flush()
                let spaces = line.prefix { $0 == " " || $0 == "\t" }.reduce(0) { $0 + ($1 == "\t" ? 4 : 1) }
                out.append(.item(depth: min(spaces / 2, 6), marker: marker, text: rest))
            } else if para.isEmpty, line.first == " ", case .item(let d, let m, let text)? = out.last, i >= 2,
                !lines[i - 2].trimmingCharacters(in: .whitespaces).isEmpty
            {
                // An indented line right under an item carries it on.
                out[out.count - 1] = .item(depth: d, marker: m, text: text + "\n" + t)
            } else {
                para.append(t)
            }
        }
        flush()
        return out
    }

    private static func item(_ t: String) -> (String, String)? {
        if let f = t.first, "-*+".contains(f), t.dropFirst().first == " " {
            return ("•", t.dropFirst(2).trimmingCharacters(in: .whitespaces))
        }
        let n = t.prefix { $0.isNumber }
        guard !n.isEmpty, n.count < 5, let dot = t.dropFirst(n.count).first, dot == "." || dot == ")", t.dropFirst(n.count + 1).first == " "
        else { return nil }
        return ("\(n).", t.dropFirst(n.count + 2).trimmingCharacters(in: .whitespaces))
    }
    private static func isDivider(_ s: String) -> Bool {
        let t = s.trimmingCharacters(in: .whitespaces)
        return t.contains("-") && t.contains("|") && t.allSatisfy { "|-: ".contains($0) }
    }
    private static func cells(_ s: String) -> [String] {
        var t = Substring(s.trimmingCharacters(in: .whitespaces))
        if t.hasPrefix("|") { t = t.dropFirst() }
        if t.hasSuffix("|"), !t.hasSuffix("\\|") { t = t.dropLast() }
        return t.replacingOccurrences(of: "\\|", with: "\u{1}").split(separator: "|", omittingEmptySubsequences: false)
            .map { $0.replacingOccurrences(of: "\u{1}", with: "|").trimmingCharacters(in: .whitespaces) }
    }
}

/// Marks comments, strings, numbers and keywords. It knows no grammar, only what most languages share.
public enum CodeTokens {
    public enum Kind: Sendable { case plain, comment, string, number, keyword }
    public struct Run: Equatable, Sendable { public var kind: Kind, text: String }

    private static let keywords: Set<String> = Set(
        """
        func function fn def class struct enum interface protocol extension impl trait type let var const static final public private internal protected \
        import from export package use using namespace include return if else elif for while do switch case default break continue guard where in of is as \
        try catch throw throws finally except raise with async await yield new delete self this super nil null None true false True False and or not \
        void int string bool float double select insert update create table into values set join on group order by limit then fi done esac echo local end
        """.split(whereSeparator: \.isWhitespace).map(String.init))

    public static func runs(_ code: String, language: String) -> [Run] {
        guard !["", "text", "txt", "plain", "console", "output"].contains(language) else { return [Run(kind: .plain, text: code)] }
        let hash = [
            "python", "py", "bash", "sh", "zsh", "shell", "ruby", "rb", "yaml", "yml", "toml", "perl", "r", "dockerfile", "make",
            "makefile",
        ].contains(language)
        let dashes = ["sql", "lua", "haskell"].contains(language)
        let slashes = !hash && !dashes && !["json", "html", "xml", "css"].contains(language)
        let c = Array(code)
        var out: [Run] = []
        var i = 0
        func add(_ k: Kind, _ to: Int) {
            let s = String(c[i..<to])
            if out.last?.kind == k { out[out.count - 1].text += s } else { out.append(Run(kind: k, text: s)) }
            i = to
        }
        func lineEnd(_ from: Int) -> Int { c[from...].firstIndex(of: "\n") ?? c.count }
        while i < c.count {
            let ch = c[i]
            let next = i + 1 < c.count ? c[i + 1] : " "
            if (hash && ch == "#" && (i == 0 || c[i - 1].isWhitespace)) || (dashes && ch == "-" && next == "-")
                || (slashes && ch == "/" && next == "/")
            {
                add(.comment, lineEnd(i))
            } else if ch == "/", next == "*", !hash {
                var j = i + 2
                while j < c.count, !(c[j] == "/" && c[j - 1] == "*" && j > i + 2) { j += 1 }
                add(.comment, min(j + 1, c.count))
            } else if ch == "\"" || ch == "'" || ch == "`" {
                var j = i + 1
                while j < c.count, c[j] != ch, c[j] != "\n" || ch == "`" { j += c[j] == "\\" ? 2 : 1 }
                // An apostrophe with no partner on its line is not a string.
                if j < c.count, c[j] == ch { add(.string, j + 1) } else { add(.plain, i + 1) }
            } else if ch.isLetter || ch == "_" {
                var j = i
                while j < c.count, c[j].isLetter || c[j].isNumber || c[j] == "_" { j += 1 }
                let w = String(c[i..<j])
                add(keywords.contains(w) || (language == "sql" && keywords.contains(w.lowercased())) ? .keyword : .plain, j)
            } else if ch.isNumber {
                var j = i
                while j < c.count, c[j].isHexDigit || c[j] == "." || c[j] == "x" || c[j] == "_" { j += 1 }
                add(.number, j)
            } else {
                add(.plain, i + 1)
            }
        }
        return out
    }
}
