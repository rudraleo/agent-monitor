import Foundation

/// Splits a shell command into the plain commands in it, well enough to tell what is run from what is only mentioned
/// in a string, a comment or a here-document. It is not a full shell.
enum Shell {
    struct Command: Equatable {
        var words: [String]
        /// Its input comes from the command before it.
        var isPiped = false
        /// The names it sets, such as `D=build`. A command can do only that, and then has no words.
        var sets: [String: String] = [:]
    }

    static func commands(_ text: String, depth: Int = 0) -> [Command] {
        var reader = ShellReader(text)
        let out = reader.read()
        guard depth < 3 else { return out }
        return out.flatMap { c -> [Command] in
            var c = c
            (c.words, c.sets) = bare(c.words)
            guard let name = c.words.first.map(Self.name) else { return c.sets.isEmpty ? [] : [c] }
            // What another shell is given to run is a command too.
            if ["bash", "sh", "zsh", "dash"].contains(name), !c.words.contains(where: { $0.hasPrefix(printed) }),
                let f = c.words.firstIndex(where: { $0.hasPrefix("-") && !$0.hasPrefix("--") && $0.hasSuffix("c") }), f + 1 < c.words.count
            {
                return commands(c.words[f + 1], depth: depth + 1)
            }
            if name == "eval" { return commands(c.words.dropFirst().joined(separator: " "), depth: depth + 1) }
            return [c]
        }
    }

    /// Stands for a value that the next command prints.
    static let printed = "$("

    static func name(_ word: String) -> String { (word as NSString).lastPathComponent }

    /// Without what stands before the command itself. "sudo" stays, as it matters.
    private static func bare(_ words: [String]) -> (words: [String], sets: [String: String]) {
        var w = words[...]
        var sets: [String: String] = [:]
        while let f = w.first {
            if let equals = f.firstIndex(of: "="), isName(f[..<equals]) {
                sets[String(f[..<equals])] = String(f[f.index(after: equals)...])
                w = w.dropFirst()
                continue
            }
            if [
                "if", "then", "else", "elif", "do", "while", "until", "!", "{", "}", "time", "command", "exec", "nohup", "export", "local",
                "readonly",
            ].contains(f) {
                w = w.dropFirst()
            } else if f == "xargs" {
                w = w.dropFirst()
                while let o = w.first, o.hasPrefix("-") { w = w.dropFirst(["-I", "-n", "-P", "-L"].contains(o) ? 2 : 1) }
            } else if f == "env" {
                w = withoutOptions(w.dropFirst(), taking: ["-u"])[...]
            } else if f == "timeout" {
                w = withoutOptions(w.dropFirst(), taking: ["-s", "-k"]).dropFirst()
            } else {
                break
            }
        }
        return (Array(w), sets)
    }
    /// What follows a command's own options, some of which take the next word.
    static func withoutOptions(_ words: ArraySlice<String>, taking: Set<String>) -> [String] {
        var w = words
        while let f = w.first, f.hasPrefix("-") { w = w.dropFirst(taking.contains(f) ? 2 : 1) }
        return Array(w)
    }
    private static func isName(_ s: Substring) -> Bool {
        s.utf8.first.map { !(48...57).contains($0) } == true
            && s.utf8.allSatisfy { $0 == 95 || (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) }
    }
}

/// Splits a command line into its commands and their words.
private struct ShellReader {
    // Bytes, because every character that means something here is one byte, and an agent can run very long commands.
    private let s: [UInt8]
    private var i = 0
    private var out: [Shell.Command] = []
    private var words: [String] = []
    private var word: [UInt8] = []
    private var inWord = false
    private var piped = false
    /// The words that end the here-documents this line asks for.
    private var ends: [String] = []
    private var wantsEnd = false

    init(_ text: String) { s = Array(text.utf8) }

    private func byte(_ n: Int) -> UInt8 { n < s.count ? s[n] : 32 }
    private mutating func endWord() {
        guard inWord else { return }
        let w = String(decoding: word, as: UTF8.self)
        if wantsEnd {
            ends.append(w)
            wantsEnd = false
        } else {
            words.append(w)
        }
        (word, inWord) = ([], false)
    }
    private mutating func endCommand(pipe: Bool = false) {
        endWord()
        if !words.isEmpty { out.append(Shell.Command(words: words, isPiped: piped)) }
        (words, piped) = ([], pipe)
    }

    /// From the end of a line to the end of the line that holds only `end`.
    private mutating func skipDocument(_ end: String) {
        while i + 1 < s.count {
            var j = i + 1
            while j < s.count, s[j] != 10 { j += 1 }
            let line = String(decoding: s[(i + 1)..<j], as: UTF8.self).trimmingCharacters(in: .whitespaces)
            i = min(j, s.count - 1)
            if line == end || j >= s.count { return }
        }
    }

    /// What stands in double quotes, from the first to the last one.
    private mutating func readQuoted() {
        inWord = true
        i += 1
        while i < s.count, s[i] != UInt8(ascii: "\"") {
            if s[i] == UInt8(ascii: "\\"), i + 1 < s.count { i += 1 }
            // "$(cat <<'EOF'", as in many commit messages, whose text can have quotes of its own.
            if s[i] == UInt8(ascii: "<"), byte(i + 1) == s[i] {
                var j = i + 2
                var name: [UInt8] = []
                while j < min(s.count, i + 80), s[j] != 10, s[j] != UInt8(ascii: ")") {
                    if !"-'\" \\".utf8.contains(s[j]) { name.append(s[j]) }
                    j += 1
                }
                if j < s.count, s[j] == 10, !name.isEmpty {
                    i = j
                    skipDocument(String(decoding: name, as: UTF8.self))
                }
            }
            word.append(s[i])
            i += 1
        }
    }

    mutating func read() -> [Shell.Command] {
        while i < s.count {
            let c = s[i]
            let next = byte(i + 1)
            switch c {
            case UInt8(ascii: "\\"):
                if next != 10, i + 1 < s.count {
                    word.append(next)
                    inWord = true
                }
                i += 1
            case UInt8(ascii: "'"):
                inWord = true
                i += 1
                while i < s.count, s[i] != c {
                    word.append(s[i])
                    i += 1
                }
            case UInt8(ascii: "\""): readQuoted()
            case UInt8(ascii: "#") where !inWord:
                while i + 1 < s.count, s[i + 1] != 10 { i += 1 }
            case 32, 9, 13: endWord()
            case 10:
                endCommand()
                // The text of a here-document follows the line that asks for it.
                let now = ends
                ends = []
                for end in now { skipDocument(end) }
            case UInt8(ascii: "<") where next == c && byte(i + 2) != c:
                endWord()
                wantsEnd = true
                i += 1
                if byte(i + 1) == UInt8(ascii: "-") { i += 1 }
            // "2>&1" and "&>" are not the end of a command.
            case UInt8(ascii: ">"), UInt8(ascii: "<"):
                endWord()
                if next == UInt8(ascii: "&") { i += 1 }
            case UInt8(ascii: "&") where next == UInt8(ascii: ">"): endWord()
            case UInt8(ascii: ";"), UInt8(ascii: "("), UInt8(ascii: ")"), UInt8(ascii: "`"): endCommand()
            case UInt8(ascii: "&"):
                endCommand()
                if next == c { i += 1 }
            case UInt8(ascii: "|"):
                endCommand(pipe: next != c)
                if next == c || next == UInt8(ascii: "&") { i += 1 }
            case UInt8(ascii: "$") where next == UInt8(ascii: "(") && byte(i + 2) == next:
                // Arithmetic, where "<<" is not a here-document.
                word.append(c)
                inWord = true
                while i + 1 < s.count, !(s[i] == UInt8(ascii: ")") && s[i + 1] == s[i]) { i += 1 }
                i += 1
            case UInt8(ascii: "$") where next == UInt8(ascii: "("):
                // In "D=$(mktemp -d)", the value is what the next command prints.
                if word.last == UInt8(ascii: "=") { word += Array(Shell.printed.utf8) }
                endWord()
            default:
                word.append(c)
                inWord = true
            }
            i += 1
        }
        endCommand()
        return out
    }
}
