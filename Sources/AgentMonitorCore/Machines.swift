import Foundation
import GRDB

/// Another computer whose agent history is copied here over SSH. Nothing is installed on it or changed there.
public struct Machine: Codable, Identifiable, Hashable, Sendable {
    public var id = UUID()
    /// What `ssh` connects to: a name from ~/.ssh/config, or user@address.
    public var host = ""
    public var name = ""
    public var isOn = true
    public init() {}
    public var label: String { name.isEmpty ? host : name }

    public static func check(_ host: String) throws {
        guard !host.isEmpty, host.count < 200, !host.hasPrefix("-"), host.isWhole("[A-Za-z0-9._@-]+") else {
            throw ToolError("Enter a host as you would after ssh, like mini.local or me@192.168.1.20.")
        }
    }
}

public struct Machines: Sendable {
    let root: String, rsync: String
    public init(root: URL = Store.defaultURL.deletingLastPathComponent().appendingPathComponent("machines")) {
        self.init(root: root.path, rsync: "/usr/bin/rsync")
    }
    init(root: String, rsync: String) { (self.root, self.rsync) = (root, rsync) }

    public func folder(_ m: Machine) -> String { root + "/" + m.id.uuidString }

    /// Only conversation files are asked for; settings and sign-ins stay where they are.
    /// `folders` are the ones looked in, for agents that keep other things beside their conversations.
    struct Source: Sendable { var from: String, to: String, files: [String], folders = ["*/"] }
    static let sources = [
        Source(from: ".claude/projects/", to: "claude", files: ["*.jsonl", "calls.jsonl.record", "*.meta.json", "wf_*.json"]),
        Source(from: ".grok/sessions/", to: "grok", files: ["updates.jsonl", "summary.json", "signals.json"]),
        Source(from: ".codex/sessions/", to: "codex", files: ["rollout-*.jsonl"]),
        Source(
            from: ".gemini/", to: "antigravity", files: ["transcript_full.jsonl"],
            folders: [
                "/antigravity*/", "/antigravity*/brain/", "/antigravity*/brain/*/", "/antigravity*/brain/*/.system_generated/",
                "/antigravity*/brain/*/.system_generated/logs/",
            ]),
        Source(
            from: ".gemini/tmp/", to: "gemini", files: ["session-*.json", "session-*.jsonl", ".project_root"],
            folders: ["/*/", "/*/chats/"]),
        Source(from: ".copilot/session-state/", to: "copilot", files: ["events.jsonl"], folders: ["/*/"]),
        Source(
            from: ".cursor/projects/", to: "cursor", files: ["*.jsonl"],
            folders: ["/*/", "/*/agent-transcripts/", "/*/agent-transcripts/*/"]),
    ]

    static func arguments(_ m: Machine, _ s: Source, into dir: String) -> [String] {
        ["-rtz", "--inplace", "--prune-empty-dirs", "--timeout=30", "-e", "/usr/bin/ssh -o BatchMode=yes -o ConnectTimeout=10"]
            + (s.folders + s.files).map { "--include=" + $0 } + ["--exclude=*", "\(m.host):\(s.from)", dir + "/" + s.to + "/"]
    }

    /// Copies what is new. An agent that isn't used on that computer is skipped.
    public func sync(_ m: Machine) throws {
        try Machine.check(m.host)
        let dir = folder(m)
        var copied = false
        for s in Self.sources {
            try FileManager.default.createDirectory(
                atPath: dir + "/" + s.to, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let r = try Program.run(rsync, Self.arguments(m, s, into: dir), home: AgentMonitorCore.home, timeout: 1800)
            let why = String(decoding: r.err, as: UTF8.self)
            if r.status == 0 {
                copied = true
                continue
            }
            if why.localizedCaseInsensitiveContains("no such file") { continue }
            if why.contains("Host key verification failed") {
                throw ToolError("This Mac hasn't connected to \(m.host) before. Run ssh \(m.host) once in Terminal and accept its key.")
            }
            if why.contains("Permission denied") {
                throw ToolError("\(m.host) refused the sign-in. It needs an SSH key that works without a password.")
            }
            let last =
                why.split(separator: "\n").first { $0.hasPrefix("ssh:") || $0.contains("rsync") }.map(String.init) ?? "error \(r.status)"
            throw ToolError("Copying from \(m.host) failed: \(last)")
        }
        if !copied { throw ToolError("No agent history was found on \(m.host).") }
    }

    func adapters(_ all: [Machine]) -> [any TranscriptAdapter] {
        all.flatMap { m -> [any TranscriptAdapter] in
            let d = folder(m)
            return [
                ClaudeAdapter(root: d + "/claude"), GrokAdapter(root: d + "/grok"), CodexAdapter(root: d + "/codex"),
                AntigravityAdapter(root: d + "/antigravity"), CursorAdapter(root: d + "/cursor"),
                GeminiAdapter(root: d + "/gemini"), CopilotAdapter(root: d + "/copilot"),
            ]
        }
    }
}

extension Store {
    /// Forgets a machine's sessions and deletes the copies made here.
    public func remove(_ m: Machine, from machines: Machines) throws {
        let dir = machines.folder(m)
        let like = dir + "/"
        let ids = try pool.read {
            try Int64.fetchAll($0, sql: "SELECT id FROM events WHERE substr(path, 1, ?) = ?", arguments: [like.count, like])
        }
        try archive.remove(events: ids)
        try pool.write { db in
            try db.execute(
                sql: "DELETE FROM agents WHERE session IN (SELECT id FROM sessions WHERE machine = ?)", arguments: [m.id.uuidString])
            try db.execute(
                sql: "DELETE FROM marks WHERE session IN (SELECT id FROM sessions WHERE machine = ?)", arguments: [m.id.uuidString])
            try db.execute(sql: "DELETE FROM sessions WHERE machine = ?", arguments: [m.id.uuidString])
            for t in ["events", "usage", "totals", "pulls", "again", "files"] {
                try db.execute(sql: "DELETE FROM \(t) WHERE substr(path, 1, ?) = ?", arguments: [like.count, like])
            }
        }
        if FileManager.default.fileExists(atPath: dir) { try FileManager.default.removeItem(atPath: dir) }
    }
}
