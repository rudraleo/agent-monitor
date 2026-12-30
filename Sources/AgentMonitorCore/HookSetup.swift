import Darwin
import Foundation

/// Adds and removes the hooks that tell this app when an agent needs its user.
/// Every other entry in the agent's file stays as it is, and the file is backed up first.
public struct HookSetup: Sendable {
    /// Antigravity has no event for a permission prompt, and it stops working while a hook runs, so it is left out.
    public static let clients: [AgentClient] = [.claudeCode, .grokCLI, .codex]
    static let mark = "AgentMonitor/hooks.sock"

    let home: String
    public init(home: String? = nil) { self.home = home ?? AgentMonitorCore.home }

    func file(_ c: AgentClient) -> String? {
        switch c {
        case .claudeCode: home + "/.claude/settings.json"
        // Grok reads every file in this folder, so this one is only ours.
        case .grokCLI: home + "/.grok/hooks/agent-monitor.json"
        case .codex: home + "/.codex/hooks.json"
        default: nil
        }
    }

    /// Whether the agent has been used on this Mac.
    public func isPresent(_ c: AgentClient) -> Bool {
        let folder: String? =
            switch c {
            case .claudeCode: "/.claude"
            case .grokCLI: "/.grok"
            case .codex: "/.codex"
            default: nil
            }
        return folder.map { FileManager.default.fileExists(atPath: home + $0) } ?? false
    }

    /// Each event with what it is limited to.
    static func events(_ c: AgentClient) -> [(name: String, matcher: String?)] {
        switch c {
        case .claudeCode: [("Notification", "permission_prompt|elicitation_dialog|elicitation_url_dialog|agent_needs_input")]
        // Grok reports being idle however a turn ended.
        case .grokCLI: [("Notification", "permission_prompt|idle_prompt"), ("UserPromptSubmit", nil)]
        case .codex: [("PermissionRequest", nil), ("UserPromptSubmit", nil), ("Stop", nil), ("Interrupt", nil)]
        default: []
        }
    }

    /// Prints nothing and always succeeds, so it can neither answer for the user nor hold up the agent.
    static func command(_ c: AgentClient) -> String {
        let send = "/usr/bin/nc -U -w 2 \"$HOME/Library/Application Support/AgentMonitor/hooks.sock\" >/dev/null 2>&1 || true"
        return c == .claudeCode ? send : "{ echo \(c.rawValue); cat; } | " + send
    }

    private static func entry(_ c: AgentClient, _ event: String, _ matcher: String?) -> JSON {
        // Codex allows an interrupt hook three seconds at most.
        var e: JSON = [
            "hooks": [["type": "command", "command": command(c), "async": true, "timeout": event == "Interrupt" ? 3 : 5] as JSON]
        ]
        if let matcher { e["matcher"] = matcher }
        return e
    }
    private static func isOurs(_ group: Any) -> Bool {
        ((group as? JSON)?.list("hooks") ?? []).contains { $0.str("command").contains(mark) }
    }
    private func groups(_ c: AgentClient, _ event: String) throws -> [Any] {
        guard let path = file(c), let d = FileManager.default.contents(atPath: path) else { return [] }
        let name = (path as NSString).lastPathComponent
        guard let o = PluginContents.object(d) else { throw ToolError("\(name) is not valid JSON, so it was left alone.") }
        guard let all = o["hooks"] else { return [] }
        guard let hooks = all as? JSON, hooks[event] == nil || hooks[event] is [Any] else {
            throw ToolError("The hooks in \(name) have an unexpected form, so it was left alone.")
        }
        return hooks[event] as? [Any] ?? []
    }

    public func isOn(_ c: AgentClient) -> Bool {
        let events = Self.events(c)
        return !events.isEmpty && events.allSatisfy { e in ((try? groups(c, e.name)) ?? []).contains(where: Self.isOurs) }
    }

    /// Safe to repeat: an entry of ours is replaced, never added twice.
    public func set(_ c: AgentClient, on: Bool) throws {
        guard let path = file(c) else { throw ToolError("\(c.name) has no hooks for this.") }
        // Read all of them first, so a file with a problem is not half changed.
        let current = try Self.events(c).map { ($0, try groups(c, $0.name)) }
        for (event, groups) in current {
            let others = groups.filter { !Self.isOurs($0) }
            let wanted = on ? others + [Self.entry(c, event.name, event.matcher)] : others
            if NSArray(array: wanted).isEqual(to: groups) { continue }
            try JSONFile.set(path, ["hooks", event.name], wanted.isEmpty ? nil : wanted)
        }
    }
}

// MARK: Plan limits

extension HookSetup {
    // Claude Code tells only its status line how much of the plan is used. This passes that on and
    // then runs the status line that was there, so what the user sees stays the same.
    // The x keeps a line end at the end of the input, which $( ) would drop.
    private static let before =
        "i=$(cat; echo x); i=${i%x}; case \"$i\" in *rate_limits*) printf %s \"$i\" | /usr/bin/nc -U -w 2 \"$HOME/Library/Application Support/AgentMonitor/hooks.sock\" >/dev/null 2>&1;; esac; "
    private static let pass = "printf %s \"$i\" | { ", end = "\n}"

    static func statusLine(wrapping old: String) -> String { old.isEmpty ? before + "true" : before + pass + old + end }
    /// The command that was there, or nil if this is not ours.
    static func original(_ command: String) -> String? {
        guard command.hasPrefix(before) else { return nil }
        let rest = command.dropFirst(before.count)
        if rest == "true" { return "" }
        // Changed by hand since: what was written after our part is kept.
        guard rest.hasPrefix(pass), rest.hasSuffix(end) else {
            return rest.contains("$i") ? "i=$(cat; echo x); i=${i%x}; " + rest : String(rest)
        }
        return String(rest.dropFirst(pass.count).dropLast(end.count))
    }

    private func line() throws -> JSON {
        guard let d = FileManager.default.contents(atPath: file(.claudeCode)!) else { return [:] }
        guard let o = PluginContents.object(d) else { throw ToolError("settings.json is not valid JSON, so it was left alone.") }
        guard let l = o["statusLine"] else { return [:] }
        guard let l = l as? JSON, l.str("type") == "command" else {
            throw ToolError("The status line in settings.json has an unexpected form, so it was left alone.")
        }
        return l
    }
    public var readsLimits: Bool { ((try? line()).map { Self.original($0.str("command")) } ?? nil) != nil }

    public func setReadsLimits(_ on: Bool) throws {
        var l = try line()
        let command = l.str("command")
        let old = Self.original(command)
        guard (old != nil) != on else { return }
        let new = on ? Self.statusLine(wrapping: command) : old!
        (l["type"], l["command"]) = ("command", new)
        try JSONFile.set(file(.claudeCode)!, ["statusLine"], new.isEmpty ? nil : l)
    }
}

/// Where a process runs, for bringing its window forward.
public enum ProcessPlace {
    static func info(_ pid: Int32) -> proc_bsdinfo? {
        var i = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        return proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &i, size) == size ? i : nil
    }

    /// The process that started this one, the one before that, and so on.
    public static func ancestors(_ pid: Int32) -> [Int32] {
        var out: [Int32] = []
        var p = pid
        while out.count < 40, let i = info(p), i.pbi_ppid > 1 {
            p = Int32(i.pbi_ppid)
            out.append(p)
        }
        return out
    }

    /// The app it was started from, when it no longer runs inside that app: macOS notes the app in what it starts.
    public static func startedBy(_ pid: Int32) -> String? {
        ([pid] + ancestors(pid)).lazy.compactMap { ProcessSampler.environment($0, "__CFBundleIdentifier") }.first { !$0.isEmpty }
    }

    /// Whether one of the processes above it is a helper of the app with this program, as herdr-core is of Herdr.
    public static func isUnderHelper(_ pid: Int32, of program: String) -> Bool {
        ancestors(pid).contains { p in
            var path = [CChar](repeating: 0, count: 4096)
            guard proc_pidpath(p, &path, UInt32(path.count)) > 0 else { return false }
            return isHelper((String(cString: path) as NSString).lastPathComponent, of: program)
        }
    }
    static func isHelper(_ name: String, of program: String) -> Bool {
        program.count > 2 && name.lowercased().hasPrefix(program.lowercased() + "-")
    }

    /// Its terminal, such as "/dev/ttys003".
    public static func terminal(_ pid: Int32) -> String? {
        guard let i = info(pid), i.e_tdev != 0, i.e_tdev != UInt32.max, let name = devname(dev_t(bitPattern: i.e_tdev), S_IFCHR) else {
            return nil
        }
        let s = String(cString: name)
        return s.isWhole("ttys[0-9]{1,6}") ? "/dev/" + s : nil
    }
}
