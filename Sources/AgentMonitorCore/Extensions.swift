import Foundation

/// What can be added to an agent.
public enum ExtensionKind: String, Codable, CaseIterable, Sendable, Identifiable {
    case plugin, mod, skill, mcp, hook, subagent, command, memory, keybinding, setting
    public var id: String { rawValue }
    public var label: String {
        switch self {
        case .plugin: "Plugins"
        case .mod: "Mods"
        case .skill: "Skills"
        case .mcp: "MCP servers"
        case .hook: "Hooks"
        case .subagent: "Subagents"
        case .command: "Commands"
        case .memory: "Memory and instructions"
        case .keybinding: "Keyboard shortcuts"
        case .setting: "Settings"
        }
    }
}

public struct AgentExtension: Identifiable, Sendable, Hashable {
    public enum Action: Sendable, Hashable { case toggle, remove, update, configure, copy, edit }

    public var client: AgentClient
    public var kind: ExtensionKind
    /// The name the agent's own commands use, such as `playwright@claude-plugins-official`.
    public var key: String
    public var name: String
    public var detail = ""
    public var version = ""
    public var origin = ""
    public var path = ""
    /// nil when the agent doesn't say.
    public var enabled: Bool?
    public var contents = PluginContents()
    public var actions: Set<Action> = []

    public var id: String { "\(client.rawValue)|\(kind.rawValue)|\(key)|\(path)" }
    public var isManaged: Bool { !actions.isEmpty }
}

/// What a plugin brings with it.
public struct PluginContents: Sendable, Hashable {
    public var skills: [String] = [], subagents: [String] = [], commands: [String] = [], mcp: [String] = []
    public var hasHooks = false, hasMods = false
    public init() {}

    public var isEmpty: Bool { skills.isEmpty && subagents.isEmpty && commands.isEmpty && mcp.isEmpty && !hasHooks && !hasMods }

    /// From the files below a plugin's folder, each path relative to it.
    /// `read` gives the text of the few files whose content matters.
    public init(files: [String], read: (String) -> Data?) {
        let manifest =
            [".claude-plugin/plugin.json", "plugin.json", ".cursor-plugin/plugin.json"].first(where: files.contains)
            .flatMap { PluginContents.object(read($0)) } ?? [:]
        // Skills count only where agents look for them; repositories keep other copies and examples.
        let named = manifest["skills"] as? [String] ?? [manifest.str("skills")]
        let roots = Set(["skills"] + named.map { $0.split(separator: "/").filter { $0 != "." }.joined(separator: "/") }).filter {
            !$0.isEmpty
        }
        for f in files {
            let parts = f.split(separator: "/").map(String.init)
            guard let last = parts.last, parts.count > 1 else { continue }
            if last == "SKILL.md", roots.contains(where: { f.hasPrefix($0 + "/") }) { skills.append(parts[parts.count - 2]) }
            if parts.count == 2, last.hasSuffix(".md"), last.lowercased() != "readme.md" {
                if parts[0] == "agents" { subagents.append(String(last.dropLast(3))) }
                if parts[0] == "commands" { commands.append(String(last.dropLast(3))) }
            }
        }
        if skills.isEmpty, files.contains("SKILL.md") {
            skills = [FrontMatter.parse(String(decoding: read("SKILL.md") ?? Data(), as: UTF8.self))["name"] ?? "One skill"]
        }
        skills = Array(Set(skills)).sorted()
        subagents.sort()
        commands.sort()
        if files.contains("hooks/hooks.json"), let o = PluginContents.object(read("hooks/hooks.json")) {
            hasMods = !(o["modules"] as? [Any] ?? []).isEmpty
            hasHooks = !o.obj("hooks").isEmpty
        }
        var servers = manifest.obj("mcpServers")
        if files.contains(".mcp.json"), let o = PluginContents.object(read(".mcp.json")) {
            // Both `{"mcpServers": {…}}` and the servers on their own are in use.
            servers.merge(o["mcpServers"] as? JSON ?? o) { a, _ in a }
        }
        mcp = servers.keys.sorted()
    }

    static func object(_ d: Data?) -> JSON? { d.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? JSON }

    /// Reads a plugin already on this Mac.
    static func installed(at root: String) -> PluginContents {
        var files: [String] = []
        let base = URL(fileURLWithPath: root).resolvingSymlinksInPath()
        // By path, because this form gives paths relative to the folder even when it is reached through a link.
        guard let e = FileManager.default.enumerator(atPath: base.path) else { return .init() }
        for case let f as String in e {
            if ["node_modules", ".git", ".venv"].contains((f as NSString).lastPathComponent) {
                e.skipDescendants()
                continue
            }
            files.append(f)
            if files.count > 20_000 { break }
        }
        return PluginContents(files: files) { try? Data(contentsOf: base.appendingPathComponent($0)) }
    }
}

/// One MCP server's settings. Values of variables and headers stay out of every description.
public struct MCPServer: Sendable, Hashable {
    public var name = "", command = "", args: [String] = [], url = ""
    public var env: [String: String] = [:], headers: [String: String] = [:]
    public init() {}

    init(name: String, _ o: JSON) {
        self.name = name
        command = o.str("command")
        args = o["args"] as? [String] ?? []
        url = o.str("url").isEmpty ? o.str("serverUrl") : o.str("url")
        env = o["env"] as? [String: String] ?? [:]
        headers = o["headers"] as? [String: String] ?? [:]
    }

    var json: JSON {
        var o: JSON = [:]
        if url.isEmpty {
            o["command"] = command
            o["args"] = args
            if !env.isEmpty { o["env"] = env }
        } else {
            o["type"] = "http"
            o["url"] = url
            if !headers.isEmpty { o["headers"] = headers }
        }
        return o
    }

    public var summary: String {
        var s = url.isEmpty ? Redact.arguments([command] + args) : Redact.url(url)
        let names = env.keys.sorted() + headers.keys.sorted()
        if !names.isEmpty { s += "  (sets \(names.joined(separator: ", ")))" }
        return s
    }
}

/// Hides values that look like credentials before anything is shown.
enum Redact {
    /// Keys and tokens in forms their makers publish, private keys, passwords in addresses, and values given to a name like "token".
    private static let patterns: [(NSRegularExpression, String)] = [
        (
            #"\b(?:sk-(?=[\w-]*\d)[\w-]{20,}|gh[pousr]_[A-Za-z0-9]{30,}|github_pat_\w{30,}|glpat-[\w-]{20,}|xox[abeprs]-[A-Za-z0-9-]{10,}|xai-[A-Za-z0-9]{40,}|(?:AKIA|ASIA)[0-9A-Z]{16}|AIza[\w-]{35}|npm_[A-Za-z0-9]{36}|hf_[A-Za-z0-9]{30,}|[rs]k_(?:live|test)_[A-Za-z0-9]{16,}|SG\.[\w-]{20,}\.[\w-]{20,}|eyJ[\w-]{10,}\.eyJ[\w-]{10,}\.[\w-]{10,})"#,
            "•••"
        ),
        (#"-----BEGIN [A-Z ]*PRIVATE KEY-----[\s\S]*?(?:-----END [A-Z ]*PRIVATE KEY-----|\z)"#, "•••"),
        (#"(://[^\s/:@"']{0,100}:)[^\s/@"']{3,200}@"#, "$1•••@"),
        (
            #"(?i)((?:api[_-]?key|secret|token|passwd|password|access[_-]?key|authorization)(?:\\?["'])?\s{0,3}[:=]\s{0,3}(?:\\?["'])?(?:bearer\s+|basic\s+)?)(?=[A-Za-z+/=_~-]{0,200}\d)(?=[\d+/=_~-]{0,200}[A-Za-z])[\w+/=~-]{20,}"#,
            "$1•••"
        ),
    ].map { (try! NSRegularExpression(pattern: $0.0), $0.1) }

    /// Text without the secrets it can recognise. It can't know every kind.
    static func text(_ s: String) -> String {
        var out = s
        for (p, with) in patterns where p.firstMatch(in: out, range: NSRange(location: 0, length: out.utf16.count)) != nil {
            out = p.stringByReplacingMatches(in: out, range: NSRange(location: 0, length: out.utf16.count), withTemplate: with)
        }
        return out
    }

    private static let words = ["key", "token", "secret", "password", "passwd", "auth", "credential", "bearer", "cookie"]
    static func isSecret(_ name: String) -> Bool { words.contains { name.lowercased().contains($0) } }

    static func arguments(_ a: [String]) -> String {
        var hideNext = false
        return a.map { arg in
            defer { hideNext = arg.hasPrefix("-") && !arg.contains("=") && isSecret(arg) || arg == "-H" || arg == "--header" }
            if hideNext { return "•••" }
            if arg.contains("://") { return url(arg) }
            if let eq = arg.firstIndex(of: "="), isSecret(String(arg[..<eq])) { return arg[...eq] + "•••" }
            // A long unbroken run of letters and digits is more likely a key than a word.
            if arg.count >= 32, arg.contains(where: \.isNumber), arg.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }) {
                return "•••"
            }
            return arg
        }.joined(separator: " ")
    }

    static func url(_ s: String) -> String {
        guard var c = URLComponents(string: s) else { return "address hidden" }
        if c.user != nil {
            c.user = nil
            c.password = nil
        }
        let hadQuery = c.query != nil
        c.query = nil
        return (c.string ?? "") + (hadQuery ? "?…" : "")
    }
}

/// Everything configured for each agent, read from its commands and files. Changes nothing.
public struct ExtensionInventory: Sendable {
    public static let clients: [AgentClient] = [.claudeCode, .claudeDesktop, .grokDesktop, .grokCLI, .antigravity]

    public let home: String
    let tools: AgentTools
    public init(home: String? = nil) {
        self.home = home ?? AgentMonitorCore.home
        tools = AgentTools(home: self.home)
    }

    public func load(_ client: AgentClient) -> [AgentExtension] {
        let all =
            switch client {
            case .claudeCode: claudeCode()
            case .claudeDesktop: claudeDesktop()
            case .grokCLI: grokCLI()
            case .grokDesktop: grokBuild()
            case .antigravity: antigravity()
            case .grokBot, .codex, .geminiCLI, .openCode, .copilotCLI, .cline, .aider: [AgentExtension]()
            }
        return all.sorted { ($0.name.lowercased(), $0.path) < ($1.name.lowercased(), $1.path) }
    }

    // MARK: Agents

    private func claudeCode() -> [AgentExtension] {
        let c = AgentClient.claudeCode
        let settings = json("/.claude/settings.json")
        var out: [AgentExtension] = []
        for p in tools.json(.claude, ["plugin", "list", "--json"]) as? [JSON] ?? [] {
            let id = p.str("id")
            let scope = p.str("scope")
            let at = id.lastIndex(of: "@")
            let market = at.map { String(id[id.index(after: $0)...]) } ?? ""
            let contents = p.str("installPath").isEmpty ? PluginContents() : .installed(at: p.str("installPath"))
            // Built-in plugins have no folder. Those that only add a skill say so.
            let isMod = contents.hasMods || market == "builtin" && p.str("category") != "skills-and-agents"
            var e = AgentExtension(client: c, kind: isMod ? .mod : .plugin, key: id, name: at.map { String(id[..<$0]) } ?? id)
            e.version = p.str("version")
            if !p.str("displayName").isEmpty { e.name = p.str("displayName") }
            if e.version == "unknown" { e.version = "" }
            e.detail = p.str("summary")
            if e.detail.isEmpty { e.detail = manifest(p.str("installPath")).str("description") }
            e.origin = market == "builtin" ? "Built in" : market == "synced" ? "Your Claude account" : market
            e.path = p.str("installPath")
            e.enabled = p.bool("enabled")
            e.contents = contents
            if scope == "user" || scope == "synced" { e.actions = [.toggle] }
            if scope == "user", market != "builtin" { e.actions.formUnion([.remove, .update]) }
            if p.bool("hasUserConfig") { e.actions.insert(.configure) }
            if scope == "project" || scope == "local" { e.origin += ", \(scope) only" }
            out.append(e)
        }
        let overrides = settings.obj("skillOverrides")
        for var s in skills(c, "/.claude/skills", origin: "Yours") {
            s.enabled = overrides.str(s.key) != "off"
            s.actions.insert(.toggle)
            out.append(s)
        }
        for account in folders("/.claude/skills/synced") {
            out += skills(c, "/.claude/skills/synced/" + account, origin: "Your Claude account", owned: false)
        }
        let state = json("/.claude.json")
        out += servers(c, state.obj("mcpServers"), origin: "Every project", path: home + "/.claude.json", actions: [.remove, .copy])
        for (project, v) in state.obj("projects") {
            out += servers(
                c, (v as? JSON ?? [:]).obj("mcpServers"), origin: (project as NSString).lastPathComponent + " only", path: project,
                actions: [.copy])
        }
        out += markdown(c, .subagent, "/.claude/agents") + markdown(c, .command, "/.claude/commands")
        out += instructions(c, "/.claude/CLAUDE.md", "Every project", "Instructions Claude reads in every session.", offer: true)
        for f in files("/.claude/rules", ".md") {
            out += instructions(c, "/.claude/rules/" + f, "Every project", "A rule for every project.")
        }
        let projects = state.obj("projects").keys.sorted()
        let named = Dictionary(
            projects.map {
                ($0.replacingOccurrences(of: "[^A-Za-z0-9]", with: "-", options: .regularExpression), Self.shortName($0, among: projects))
            }, uniquingKeysWith: { a, _ in a })
        for folder in folders("/.claude/projects") {
            for f in files("/.claude/projects/\(folder)/memory", ".md") {
                out += instructions(c, "/.claude/projects/\(folder)/memory/\(f)", named[folder] ?? folder, "Saved by Claude.")
            }
        }
        for p in projects {
            out += projectFiles(c, p, Self.shortName(p, among: projects), ["CLAUDE.md", ".claude/CLAUDE.md", "CLAUDE.local.md"])
        }
        out += keybindings(c, "/.claude/keybindings.json")
        out += hooks(c, "/.claude/settings.json") + self.settings(c, "/.claude/settings.json")
        return out
    }

    private static let desktop = "/Library/Application Support/Claude"

    private func claudeDesktop() -> [AgentExtension] {
        let c = AgentClient.claudeDesktop
        let d = Self.desktop
        var out: [AgentExtension] = []
        for f in folders(d + "/Claude Extensions") {
            let m = json("\(d)/Claude Extensions/\(f)/manifest.json")
            guard !m.isEmpty else { continue }
            var e = AgentExtension(
                client: c, kind: .plugin, key: f, name: m.str("display_name").isEmpty ? m.str("name") : m.str("display_name"))
            e.detail = m.str("description")
            e.version = m.str("version")
            e.origin = "Desktop extension"
            e.path = "\(home)\(d)/Claude Extensions/\(f)"
            e.enabled = json("\(d)/Claude Extensions Settings/\(f).json")["isEnabled"] as? Bool
            out.append(e)
        }
        let config = d + "/claude_desktop_config.json"
        out += servers(c, json(config).obj("mcpServers"), origin: "Config file", path: home + config, actions: [.remove, .copy])
        out += settings(c, config, under: "preferences")
        return out
    }

    private func grokCLI() -> [AgentExtension] {
        let c = AgentClient.grokCLI
        let found = tools.json(.grok, ["inspect", "--json"]) as? JSON ?? [:]
        let state = Dictionary(found.list("plugins").map { ($0.str("path"), $0) }, uniquingKeysWith: { a, _ in a })
        var out: [AgentExtension] = []
        for p in tools.json(.grok, ["plugin", "list", "--json"]) as? [JSON] ?? [] {
            let contents = PluginContents.installed(at: p.str("path"))
            var e = AgentExtension(client: c, kind: .plugin, key: p.str("name"), name: p.str("name"))
            e.detail = manifest(p.str("path")).str("description")
            e.version = p.str("version")
            e.origin = p.str("marketplace").isEmpty ? "Direct install" : p.str("marketplace")
            e.path = p.str("path")
            e.enabled = state[p.str("path")]?["enabled"] as? Bool
            e.contents = contents
            e.actions = [.toggle, .remove, .update]
            out.append(e)
        }
        out += skills(c, "/.grok/skills", origin: "Yours") + skills(c, "/.agents/skills", origin: "Shared")
        for m in tools.json(.grok, ["mcp", "list", "--json"]) as? [JSON] ?? [] {
            var e = server(
                c, m.str("name"), m, origin: m.str("scope") == "user" ? "Every project" : m.str("scope"), path: home + "/.grok/config.toml")
            e.enabled = m["enabled"] as? Bool
            e.actions = m.str("scope") == "user" ? [.toggle, .remove, .copy] : [.copy]
            out.append(e)
        }
        // Grok also loads what is set up for other agents.
        for m in found.list("mcpServers") where !out.contains(where: { $0.kind == .mcp && $0.key == m.str("name") }) {
            var e = AgentExtension(client: c, kind: .mcp, key: m.str("name"), name: m.str("name"))
            e.detail =
                m.str("transport") == "stdio" ? Redact.arguments(m.str("target").components(separatedBy: " ")) : Redact.url(m.str("target"))
            e.origin = m.str("vendor").isEmpty ? "Borrowed" : "Borrowed from \(m.str("vendor").capitalized)"
            e.path = m.obj("source").str("path")
            out.append(e)
        }
        out += instructions(c, "/.grok/AGENTS.md", "Every project", "Instructions Grok reads in every session.", offer: true)
        for f in files("/.grok/rules", ".md") { out += instructions(c, "/.grok/rules/" + f, "Every project", "A rule for every project.") }
        out += instructions(c, "/.grok/memory-v2/global/MEMORY.md", "Every project", "Saved by Grok.")
        for w in folders("/.grok/memory-v2/workspaces") {
            out += instructions(c, "/.grok/memory-v2/workspaces/\(w)/MEMORY.md", w, "Saved by Grok.")
        }
        let projects = json("/.claude.json").obj("projects").keys.sorted()
        for p in projects { out += projectFiles(c, p, Self.shortName(p, among: projects), ["AGENTS.md"]) }
        for f in files("/.grok/hooks", ".json") { out += hooks(c, "/.grok/hooks/" + f) }
        if FileManager.default.fileExists(atPath: home + "/.grok/config.toml") { out.append(file(c, home + "/.grok/config.toml")) }
        return out
    }

    private func grokBuild() -> [AgentExtension] {
        let c = AgentClient.grokDesktop
        var out: [AgentExtension] = []
        func add(_ path: String, _ name: String, _ origin: String, owned: Bool) {
            let m = manifest(home + path)
            var e = AgentExtension(client: c, kind: .plugin, key: name, name: name)
            e.detail = m.str("description")
            e.version = m.str("version")
            e.origin = origin
            e.path = home + path
            e.contents = .installed(at: home + path)
            if owned { e.actions = [.remove] }
            out.append(e)
        }
        for p in folders("/.cursor/plugins/local") { add("/.cursor/plugins/local/" + p, p, "Local folder", owned: true) }
        for market in folders("/.cursor/plugins/cache") {
            for p in folders("/.cursor/plugins/cache/\(market)") {
                let root = "/.cursor/plugins/cache/\(market)/\(p)"
                // One folder for each downloaded version; the newest is the one in use.
                let newest = folders(root).max { modified(root + "/" + $0) < modified(root + "/" + $1) }
                if let newest { add("\(root)/\(newest)", p, market, owned: false) }
            }
        }
        out += skills(c, "/.cursor/skills", origin: "Yours") + skills(c, "/.agents/skills", origin: "Shared")
        out += skills(c, "/.cursor/skills-cursor", origin: "Built in", owned: false)
        out += servers(
            c, json("/.cursor/mcp.json").obj("mcpServers"), origin: "Every project", path: home + "/.cursor/mcp.json",
            actions: [.remove, .copy])
        out += markdown(c, .subagent, "/.cursor/agents") + markdown(c, .command, "/.cursor/commands") + hooks(c, "/.cursor/hooks.json")
        return out
    }

    private func antigravity() -> [AgentExtension] {
        let c = AgentClient.antigravity
        var out: [AgentExtension] = []
        for p in tools.json(.agy, ["plugin", "list", "--json"]) as? [JSON] ?? [] {
            var e = AgentExtension(client: c, kind: .plugin, key: p.str("name"), name: p.str("name"))
            e.detail = manifest(p.str("path")).str("description")
            e.version = p.str("version")
            e.origin = p.str("source")
            e.path = p.str("path")
            e.enabled = p["enabled"] as? Bool
            e.contents = .installed(at: p.str("path"))
            e.actions = [.toggle, .remove]
            out.append(e)
        }
        out += skills(c, "/.gemini/config/skills", origin: "Yours")
        out += instructions(c, "/.gemini/GEMINI.md", "Every project", "Instructions Antigravity reads in every session.", offer: true)
        let config = "/.gemini/config/mcp_config.json"
        for (name, v) in json(config).obj("mcpServers") {
            let o = v as? JSON ?? [:]
            var e = server(c, name, o, origin: "Every project", path: home + config)
            e.enabled = !o.bool("disabled")
            e.actions = [.toggle, .remove, .copy]
            out.append(e)
        }
        out += hooks(c, "/.gemini/config/hooks.json") + settings(c, "/.gemini/config/config.json", under: "userSettings")
        return out
    }

    // MARK: Files

    func json(_ path: String) -> JSON { PluginContents.object(FileManager.default.contents(atPath: home + path)) ?? [:] }

    private func manifest(_ root: String) -> JSON {
        for f in [".claude-plugin/plugin.json", "plugin.json", ".cursor-plugin/plugin.json"] {
            if let o = PluginContents.object(FileManager.default.contents(atPath: root + "/" + f)) { return o }
        }
        return [:]
    }

    private func folders(_ path: String) -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: home + path)) ?? []
        return names.filter {
            var dir: ObjCBool = false
            return !$0.hasPrefix(".") && FileManager.default.fileExists(atPath: "\(home)\(path)/\($0)", isDirectory: &dir) && dir.boolValue
        }.sorted()
    }
    private func files(_ path: String, _ suffix: String) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: home + path)) ?? []).filter { $0.hasSuffix(suffix) && !$0.hasPrefix(".") }
            .sorted()
    }
    private func modified(_ path: String) -> Date {
        (try? FileManager.default.attributesOfItem(atPath: home + path))?[.modificationDate] as? Date ?? .distantPast
    }

    private func skills(_ c: AgentClient, _ dir: String, origin: String, owned: Bool = true) -> [AgentExtension] {
        folders(dir).compactMap { f in
            let path = "\(home)\(dir)/\(f)"
            guard let d = FileManager.default.contents(atPath: path + "/SKILL.md") else { return nil }
            let head = FrontMatter.parse(String(decoding: d.prefix(16_384), as: UTF8.self))
            // Agents match a skill by its folder.
            var e = AgentExtension(client: c, kind: .skill, key: f, name: f)
            e.detail = head["description"] ?? ""
            e.origin = origin
            e.path = path
            e.actions = owned ? [.remove, .copy, .edit] : [.copy]
            return e
        }
    }

    private func markdown(_ c: AgentClient, _ kind: ExtensionKind, _ dir: String) -> [AgentExtension] {
        files(dir, ".md").map { f in
            let path = "\(home)\(dir)/\(f)"
            let text = String(decoding: (FileManager.default.contents(atPath: path) ?? Data()).prefix(16_384), as: UTF8.self)
            var e = AgentExtension(client: c, kind: kind, key: String(f.dropLast(3)), name: String(f.dropLast(3)))
            e.detail = FrontMatter.parse(text)["description"] ?? ""
            e.origin = "Yours"
            e.path = path
            e.actions = [.remove, .edit]
            return e
        }
    }

    /// With `offer`, a file that isn't there yet is listed so it can be written.
    private func instructions(_ c: AgentClient, _ path: String, _ origin: String, _ what: String, offer: Bool = false) -> [AgentExtension] {
        instructions(c, at: home + path, origin, what, offer: offer)
    }
    private func instructions(_ c: AgentClient, at path: String, _ origin: String, _ what: String, offer: Bool = false) -> [AgentExtension]
    {
        let there = FileManager.default.fileExists(atPath: path)
        guard there || offer else { return [] }
        let text = String(decoding: (there ? FileManager.default.contents(atPath: path) ?? Data() : Data()).prefix(16_384), as: UTF8.self)
        var e = AgentExtension(client: c, kind: .memory, key: path, name: (path as NSString).lastPathComponent)
        e.detail = there ? FrontMatter.parse(text)["description"] ?? what : "\(what) Not written yet."
        e.origin = origin
        e.path = path
        e.actions = [.edit]
        return [e]
    }

    /// A folder's own name, with the one above it when two projects share that name.
    static func shortName(_ path: String, among all: [String]) -> String {
        let name = (path as NSString).lastPathComponent
        guard all.contains(where: { $0 != path && ($0 as NSString).lastPathComponent == name }) else { return name }
        return ((path as NSString).deletingLastPathComponent as NSString).lastPathComponent + "/" + name
    }

    /// Instruction files kept in a project. Folders that macOS guards are skipped, as looking there makes it ask.
    private func projectFiles(_ c: AgentClient, _ project: String, _ label: String, _ names: [String]) -> [AgentExtension] {
        let guarded = ["Desktop", "Documents", "Downloads", "Library", "Pictures", "Movies", "Music"].map { "\(home)/\($0)" }
        guard !project.hasPrefix("/Volumes/"), !guarded.contains(where: { project == $0 || project.hasPrefix($0 + "/") }) else { return [] }
        return names.flatMap { instructions(c, at: "\(project)/\($0)", label + " only", "Instructions kept with the project.") }
    }

    private func keybindings(_ c: AgentClient, _ path: String) -> [AgentExtension] {
        json(path).list("bindings").flatMap { block in
            block.obj("bindings").map { keys, action in
                var e = AgentExtension(client: c, kind: .keybinding, key: block.str("context") + "|" + keys, name: keys)
                e.detail = action as? String ?? "Turned off"
                e.origin = block.str("context")
                e.path = home + path
                e.actions = [.edit]
                return e
            }
        }
    }

    private func server(_ c: AgentClient, _ name: String, _ o: JSON, origin: String, path: String) -> AgentExtension {
        var e = AgentExtension(client: c, kind: .mcp, key: name, name: name)
        e.detail = MCPServer(name: name, o).summary
        e.origin = origin
        e.path = path
        return e
    }
    private func servers(_ c: AgentClient, _ all: JSON, origin: String, path: String, actions: Set<AgentExtension.Action>)
        -> [AgentExtension]
    {
        all.map { name, v in
            var e = server(c, name, v as? JSON ?? [:], origin: origin, path: path)
            e.actions = actions
            return e
        }
    }

    /// Agents nest hooks differently, so this finds every command and the event it sits under.
    private func hooks(_ c: AgentClient, _ path: String) -> [AgentExtension] {
        let root = json(path)
        var out: [AgentExtension] = []
        func walk(_ v: Any, event: String, matcher: String) {
            if let list = v as? [Any] { for x in list { walk(x, event: event, matcher: matcher) } }
            guard let o = v as? JSON else { return }
            let m = o.str("matcher").isEmpty ? matcher : o.str("matcher")
            let run = o.str("command").isEmpty ? o.str("url") : o.str("command")
            if !run.isEmpty {
                var e = AgentExtension(client: c, kind: .hook, key: "\(event)#\(out.count)", name: event)
                e.detail = Redact.arguments(run.components(separatedBy: " "))
                e.origin = m.isEmpty || m == "*" ? "Always" : "For \(m)"
                e.path = home + path
                out.append(e)
                return
            }
            for (k, x) in o where x is [Any] || x is JSON { walk(x, event: k == "hooks" ? event : k, matcher: m) }
        }
        walk(path.hasSuffix("settings.json") ? root.obj("hooks") : (root["hooks"] ?? root), event: "", matcher: "")
        return out
    }

    private func file(_ c: AgentClient, _ path: String) -> AgentExtension {
        var e = AgentExtension(client: c, kind: .setting, key: path, name: (path as NSString).lastPathComponent)
        e.detail = "Configuration file"
        e.path = path
        return e
    }

    private func settings(_ c: AgentClient, _ path: String, under: String? = nil) -> [AgentExtension] {
        let root = under.map { json(path).obj($0) } ?? json(path)
        guard FileManager.default.fileExists(atPath: home + path) else { return [] }
        return [file(c, home + path)]
            + root.map { k, v in
                var e = AgentExtension(client: c, kind: .setting, key: k, name: k)
                e.detail =
                    switch v {
                    case _ where Redact.isSecret(k): "Set, value hidden"
                    case let o as JSON where o.keys.contains { $0.count >= 32 || $0.hasPrefix("/") }:
                        "\(o.count) \(o.count == 1 ? "entry" : "entries")"
                    case let o as JSON: o.isEmpty ? "Empty" : o.keys.sorted().prefix(8).joined(separator: ", ")
                    case let l as [Any]: "\(l.count) \(l.count == 1 ? "entry" : "entries")"
                    case let n as NSNumber where CFGetTypeID(n) == CFBooleanGetTypeID(): n.boolValue ? "On" : "Off"
                    case let t as String where t.count > 60 && !t.contains(" ") && !t.contains("://") && !t.hasPrefix("/"):
                        "Set, value hidden"
                    default: Redact.arguments(["\(v)"])
                    }
                e.path = home + path
                return e
            }
    }
}

/// The few `name: value` lines at the top of a skill or subagent file.
enum FrontMatter {
    static func parse(_ text: String) -> [String: String] {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map {
            $0.trimmingCharacters(in: .init(charactersIn: "\r"))
        }
        guard lines.first == "---", let end = lines.dropFirst().firstIndex(of: "---") else { return [:] }
        var out: [String: String] = [:]
        var key = ""
        for l in lines[1..<end] {
            if let first = l.first, !first.isWhitespace, let colon = l.firstIndex(of: ":") {
                key = String(l[..<colon])
                var v = l[l.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                if [">", "|", ">-", "|-"].contains(v) { v = "" }
                if v.count > 1, let q = v.first, q == "\"" || q == "'", v.last == q { v = String(v.dropFirst().dropLast()) }
                out[key] = v
            } else if !key.isEmpty {
                // Folded text continues on the lines below.
                out[key] = [out[key] ?? "", l.trimmingCharacters(in: .whitespaces)].filter { !$0.isEmpty }.joined(separator: " ")
            }
        }
        return out
    }
}

extension MCPServer {
    /// Builds a server from what someone types: a command line or a web address, and `NAME=value` or `Name: value` lines.
    public init(name: String, typed: String, values: String) throws {
        self.init()
        self.name = name.trimmingCharacters(in: .whitespaces)
        let t = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        let isWeb = t.hasPrefix("https://") || t.hasPrefix("http://")
        if isWeb {
            url = t
        } else {
            let words = try Self.words(t)
            command = words.first ?? ""
            args = Array(words.dropFirst())
        }
        for line in values.split(separator: "\n").map({ $0.trimmingCharacters(in: .whitespaces) }) where !line.isEmpty {
            guard let i = line.firstIndex(of: isWeb ? ":" : "="), i != line.startIndex else {
                throw ToolError(isWeb ? "Write each header as Name: value." : "Write each variable as NAME=value.")
            }
            let v = line[line.index(after: i)...].trimmingCharacters(in: .whitespaces)
            let k = line[..<i].trimmingCharacters(in: .whitespaces)
            if isWeb { headers[k] = v } else { env[k] = v }
        }
    }

    /// Splits on spaces, keeping quoted parts whole.
    static func words(_ s: String) throws -> [String] {
        var out: [String] = []
        var word = ""
        var quote: Character?
        var started = false
        for c in s {
            if let q = quote {
                if c == q { quote = nil } else { word.append(c) }
            } else if c == "\"" || c == "'" {
                quote = c
                started = true
            } else if c.isWhitespace {
                if started || !word.isEmpty { out.append(word) }
                word = ""
                started = false
            } else {
                word.append(c)
            }
        }
        guard quote == nil else { throw ToolError("A quote is missing its other half.") }
        return started || !word.isEmpty ? out + [word] : out
    }
}
