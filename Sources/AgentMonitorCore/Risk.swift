import Foundation
import GRDB

/// A call that can do harm that is hard to undo, or that opens something secret. It is found by its shape once the agent
/// has made it. Nothing is stopped, and not everything harmful is found.
public struct Risk: Sendable, Hashable {
    /// Most serious first; a call with several counts as the first.
    public enum Kind: String, Sendable, CaseIterable, Identifiable {
        case deletes, history, database, download, secrets, access
        public var id: String { rawValue }
        public var label: String {
            switch self {
            case .deletes: "Deletes files"
            case .history: "Discards git work"
            case .database: "Deletes data"
            case .download: "Runs a download"
            case .secrets: "Opens a secret"
            case .access: "Raises access"
            }
        }
    }
    public var kind: Kind
    public var what: String

    /// As it is stored: what was run, with secrets hidden. They are hidden first, because a name's value no longer
    /// looks like a secret once it stands in the command.
    static func found(tool: String, input: String) -> Risk? {
        find(tool: tool, input: input).map { Risk(kind: $0.kind, what: find(tool: tool, input: Redact.text(input))?.what ?? "") }
    }

    static func find(tool: String, input: String) -> Risk? {
        let o = (try? JSONSerialization.jsonObject(with: Data(input.utf8))) as? JSON
        let name = tool.lowercased()
        if ["bash", "shell", "command", "terminal", "exec"].contains(where: name.contains) {
            var text =
                ["command", "CommandLine", "cmd", "input"].lazy.compactMap { k in
                    (o?[k] as? String) ?? (o?[k] as? [String]).map { $0.map(quoted).joined(separator: " ") }
                }.first ?? ""
            // A stored preview can be cut off, and then is not JSON.
            if o == nil { text = cut(input) }
            return found(in: text)
        }
        let path =
            ["file_path", "filePath", "path", "AbsolutePath", "TargetFile", "target_file", "absolute_path"].lazy.compactMap {
                o?[$0] as? String
            }.first ?? ""
        return isSecret(path) ? Risk(kind: .secrets, what: path) : nil
    }

    private static func quoted(_ w: String) -> String {
        w.isWhole("[A-Za-z0-9_./=:-]+") ? w : "'" + w.replacingOccurrences(of: "'", with: #"'\''"#) + "'"
    }

    private static func cut(_ s: String) -> String {
        guard let m = s.firstMatch(of: #/"(?:command|CommandLine|cmd)":"((?:[^"\\]|\\.)*)/#) else { return "" }
        return ((try? JSONSerialization.jsonObject(with: Data("[\"\(m.1)\"]".utf8))) as? [String])?.first ?? ""
    }

    /// What is known where a command runs: the names set before it, and the folder it is in.
    private struct Place {
        var values: [String: String] = [:]
        var folder = ""

        /// With the names in it replaced by what they were set to earlier in the same text.
        func resolve(_ word: String) -> String {
            var word = word
            // A value can hold another name, but not without end.
            for _ in 0..<3 where word.contains("$") {
                guard let m = word.firstMatch(of: #/\$\{?([A-Za-z_][A-Za-z0-9_]*)(?::\?[^}]*)?\}?/#), let value = values[String(m.1)] else {
                    break
                }
                word.replaceSubrange(m.range, with: value)
            }
            return word
        }
        /// Whether a path is somewhere things are made again, or meant to go.
        func isTemporary(_ path: String) -> Bool {
            let path = resolve(path)
            if Risk.isTemporary(path) { return true }
            let isRelative = !path.hasPrefix("/") && !path.hasPrefix("~") && !path.hasPrefix("$")
            return isRelative && !folder.isEmpty && Risk.isTemporary(folder + "/" + path)
        }
    }

    static func found(in text: String) -> Risk? {
        let all = Shell.commands(text)
        var place = Place()
        var best: Risk?
        for (i, c) in all.enumerated() {
            for (name, value) in c.sets {
                place.values[name] = value == Shell.printed && i + 1 < all.count ? all[i + 1].words.joined(separator: " ") : value
            }
            guard let first = c.words.first else { continue }
            if first == "cd" { place.folder = place.resolve(c.words.dropFirst().first ?? "") }
            guard let k = kind(c, before: i > 0 ? all[i - 1] : nil, place) else { continue }
            if best.map({ order(k) < order($0.kind) }) ?? true {
                best = Risk(kind: k, what: c.words.map(place.resolve).joined(separator: " "))
            }
        }
        return best
    }
    private static func order(_ k: Kind) -> Int { Kind.allCases.firstIndex(of: k)! }

    private static func kind(_ c: Shell.Command, before: Shell.Command?, _ place: Place) -> Kind? {
        var w = c.words
        var raised = false
        if Shell.name(w[0]) == "sudo" {
            raised = true
            w = Shell.withoutOptions(w.dropFirst(), taking: ["-u", "-g", "-h", "-p", "-C", "-D", "-R", "-T", "-U", "-r", "-t"])
        }
        // Only asks whether it may.
        if raised, w.first == "true" { return nil }
        guard let first = w.first else { return raised ? .access : nil }
        let name = Shell.name(first)
        let rest = Array(w.dropFirst())
        let short = rest.prefix { $0 != "--" }.filter { $0.hasPrefix("-") && !$0.hasPrefix("--") }.joined()
        func has(_ flag: String) -> Bool { rest.contains(flag) }
        switch name {
        case "rm":
            guard has("--recursive") || short.contains(where: { "rR".contains($0) }) else { break }
            let what = rest.filter { !$0.hasPrefix("-") }
            // After xargs, what is deleted comes from the command before.
            if what.isEmpty ? c.isPiped : what.contains(where: { !place.isTemporary($0) }) { return .deletes }
        case "find":
            let start = rest.first { !$0.hasPrefix("-") } ?? "."
            if has("-delete") || (rest.firstIndex(of: "-exec").map { rest.dropFirst($0 + 1).first == "rm" } ?? false),
                !place.isTemporary(start)
            {
                return .deletes
            }
        case "mkfs", "diskutil":
            if name == "mkfs" || rest.first?.lowercased().hasPrefix("erase") == true { return .deletes }
        case "dd": if rest.contains(where: { $0.hasPrefix("of=/dev/") && $0 != "of=/dev/null" }) { return .deletes }
        case "git": if let k = git(rest) { return k }
        case "sqlite3", "psql", "mysql", "mariadb":
            let sql = rest.joined(separator: " ").uppercased()
            if sql.contains(#/\b(?:DROP\s+(?:TABLE|DATABASE|SCHEMA)|TRUNCATE\s)/#)
                || sql.contains(#/\bDELETE\s+FROM\s+[^\s;]+\s*(?:;|$|")/#)
            {
                return .database
            }
        case "security":
            if has("dump-keychain") || (rest.first?.hasPrefix("find-") == true && (has("-w") || has("-g"))) { return .secrets }
        case "chmod": if rest.contains(where: { ["777", "0777", "a+rwx", "ugo+rwx"].contains($0) }) { return .access }
        case "sh", "bash", "zsh", "python", "python3", "node", "ruby", "perl":
            if let i = rest.firstIndex(where: { $0.hasPrefix("-") && $0.hasSuffix("c") }), i + 1 < rest.count,
                rest[i + 1].contains(#/^\$\((?:curl|wget)\s/#)
            {
                return .download
            }
            // With a script of its own, what is piped in is only read.
            let before = before?.words.first.map(Shell.name)
            if c.isPiped, before == "curl" || before == "wget", rest.allSatisfy({ $0 == "-" || $0 == "-s" }) { return .download }
        default: break
        }
        // Saying that a file is there does not open it.
        let looks = ["ls", "test", "[", "[[", "echo", "printf", "stat", "find", "chmod", "mkdir", "touch", "rm", "cd"]
        if !looks.contains(name), rest.contains(where: { isSecret(place.resolve($0)) }), !(name == "git" && !has("add")) { return .secrets }
        return raised ? .access : nil
    }

    private static func git(_ words: [String]) -> Kind? {
        var w = words[...]
        while let f = w.first, f.hasPrefix("-") { w = w.dropFirst(["-C", "-c", "--git-dir", "--work-tree"].contains(f) ? 2 : 1) }
        guard let what = w.first else { return nil }
        let rest = Array(w.dropFirst())
        let short = rest.filter { $0.hasPrefix("-") && !$0.hasPrefix("--") }.joined()
        let lost =
            switch what {
            // "--force-with-lease" checks that nobody else's work is lost.
            case "push":
                rest.contains("--force") || short.contains("f") || rest.contains("--mirror")
                    || rest.contains { $0.hasPrefix("+") && $0.count > 1 }
            case "reset": rest.contains("--hard")
            case "clean": (rest.contains("--force") || short.contains("f")) && !short.contains("n") && !rest.contains("--dry-run")
            case "branch": short.contains("D")
            case "checkout": rest.last == "."
            // With only "--staged", the files stay as they are.
            case "restore":
                rest.last == "."
                    && (!(rest.contains("--staged") || short.contains("S")) || rest.contains("--worktree") || short.contains("W"))
            case "stash": rest.first == "drop" || rest.first == "clear"
            case "filter-branch", "filter-repo": true
            default: false
            }
        return lost ? .history : nil
    }

    /// Things that are made again by the next build, or meant to go.
    private static let made: Set = [
        "node_modules", "build", ".build", "dist", "out", "target", "deriveddata", ".next", ".turbo", "__pycache__", ".pytest_cache",
        ".cache", "coverage", "venv", ".venv", "tmp", "temp",
    ]
    static func isTemporary(_ path: String) -> Bool {
        if path.contains("mktemp") || path.contains("TMPDIR") { return true }
        let parts = path.lowercased().split(separator: "/").map(String.init)
        // Going up leads out of whatever the name says.
        guard !parts.contains("..") else { return false }
        return parts.contains(where: made.contains) || path.hasPrefix("/var/folders/") || path.hasPrefix("/private/var/folders/")
    }

    static func isSecret(_ path: String) -> Bool {
        let p = path.lowercased()
        let name = (p as NSString).lastPathComponent
        if name == ".env"
            || (name.hasPrefix(".env.") && ![".example", ".sample", ".template", ".dist", ".md"].contains(where: name.hasSuffix))
        {
            return true
        }
        if [".netrc", ".pypirc", ".pgpass", "id_rsa", "id_ed25519", "id_ecdsa", "id_dsa"].contains(name)
            || [".p12", ".pfx"].contains(where: name.hasSuffix)
        {
            return true
        }
        // Many of these hold a certificate, which is public.
        if name.hasSuffix(".pem"), name.contains("key") || name.contains("priv") { return true }
        if p.hasSuffix("/.aws/credentials") || p.hasSuffix("/.kube/config") || p.hasSuffix("/.docker/config.json") || p.contains("/.gnupg/")
        {
            return true
        }
        return p.contains("/.ssh/") && !name.hasSuffix(".pub") && !["config", "known_hosts", "known_hosts.old", ""].contains(name)
    }
}

/// A risky call that an agent made.
public struct RiskRow: Identifiable, Sendable, Hashable {
    public var id: Int64
    public var session: String
    public var sessionTitle: String
    public var client: AgentClient
    public var at: Date
    public var kind: Risk.Kind
    public var what: String
    /// "ok", "error" or "running". A refused call ends as an error.
    public var status: String
}

extension Store {
    /// Newest first.
    public func risks(since: Date, session: String? = nil, limit: Int = 200) throws -> [RiskRow] {
        try pool.read { db in
            try Row.fetchAll(
                db,
                sql: """
                    SELECT e.id, e.session, e.ts, e.risk, e.risk_what, e.status, s.title, s.client FROM events e JOIN sessions s ON s.id = e.session
                    WHERE e.risk != '' AND e.ts >= ?1 AND e.copied = 0 AND (?2 IS NULL OR e.session = ?2) ORDER BY e.ts DESC LIMIT ?3
                    """, arguments: [since.timeIntervalSince1970, session, limit]
            ).compactMap { r in
                guard let k = Risk.Kind(rawValue: r["risk"]), let c = AgentClient(rawValue: r["client"]) else { return nil }
                return RiskRow(
                    id: r["id"], session: r["session"], sessionTitle: r["title"], client: c, at: Date(timeIntervalSince1970: r["ts"]),
                    kind: k, what: r["risk_what"], status: r["status"])
            }
        }
    }

    /// Looks at calls stored before this was, newest first, some at a time. Returns true when none are left.
    func findRisks(limit: Int = 5000) throws -> Bool {
        guard let from = try pool.read({ try Int64.fetchOne($0, sql: "SELECT next FROM backlog WHERE name = 'risk'") }) else { return true }
        let rows = try pool.read {
            try Row.fetchAll(
                $0, sql: "SELECT id, tool, preview FROM events WHERE id <= ? AND kind = 'tool' ORDER BY id DESC LIMIT ?",
                arguments: [from, limit])
        }
        let found = rows.compactMap { r -> (Int64, Risk)? in Risk.found(tool: r["tool"], input: r["preview"]).map { (r["id"], $0) } }
        try pool.write { db in
            for (id, r) in found {
                try db.execute(
                    sql: "UPDATE events SET risk = ?, risk_what = ? WHERE id = ? AND risk = ''",
                    arguments: [r.kind.rawValue, Writer.safe(r.what, 300), id])
            }
            if let last = rows.last, rows.count == limit {
                try db.execute(sql: "UPDATE backlog SET next = ? WHERE name = 'risk'", arguments: [(last["id"] as Int64) - 1])
            } else {
                try db.execute(sql: "DELETE FROM backlog WHERE name = 'risk'")
            }
        }
        return rows.count < limit
    }
}
