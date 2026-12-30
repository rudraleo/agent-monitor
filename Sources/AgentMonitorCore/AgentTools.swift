import Foundation
import JavaScriptCore

public struct ToolError: LocalizedError, Equatable {
    let text: String
    public init(_ text: String) { self.text = text }
    public var errorDescription: String? { text }
}

/// Runs programs without a shell, so nothing in a name or address is interpreted.
enum Program {
    struct Result { let status: Int32, out: Data, err: Data }

    static func run(
        _ path: String, _ args: [String], home: String, stdin: Data? = nil, extra: [String: String] = [:], timeout: TimeInterval = 180
    ) throws -> Result {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        // Agents look for project settings in the current folder, so use one that has none.
        p.currentDirectoryURL = FileManager.default.temporaryDirectory
        let own = ProcessInfo.processInfo.environment
        var env = [
            "HOME": home, "PATH": AgentTools.folders(home).joined(separator: ":") + ":/usr/bin:/bin:/usr/sbin:/sbin", "LANG": "en_US.UTF-8",
            "NO_COLOR": "1",
        ]
        for k in ["USER", "LOGNAME", "TMPDIR", "SHELL", "SSH_AUTH_SOCK", "HTTPS_PROXY", "HTTP_PROXY", "NO_PROXY"] { env[k] = own[k] }
        p.environment = env.merging(extra) { _, b in b }
        let out = Pipe()
        let err = Pipe()
        let input = Pipe()
        p.standardOutput = out
        p.standardError = err
        p.standardInput = stdin == nil ? FileHandle.nullDevice : input
        try p.run()
        if let stdin {
            // A program that exits early must not take this one down with it.
            _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
            try? input.fileHandleForWriting.write(contentsOf: stdin)
            try? input.fileHandleForWriting.close()
        }
        // Both pipes are drained at once; a full one would block the program. This is done here and not on
        // another queue, as that may get no thread while every one is taken by a call that waits like this.
        let data = drain([out, err].map(\.fileHandleForReading.fileDescriptor), until: Date() + timeout) { p.terminate() }
        p.waitUntilExit()
        return Result(status: p.terminationStatus, out: data[0], err: data[1])
    }

    /// Reads all of them to their end. Calls `late` once if that takes too long, then reads on.
    private static func drain(_ files: [Int32], until end: Date, late: () -> Void) -> [Data] {
        var data = files.map { _ in Data() }
        var open = Set(files.indices)
        var isLate = false
        var buffer = [UInt8](repeating: 0, count: 65536)
        while !open.isEmpty {
            // A negative descriptor is skipped.
            var polled = files.indices.map { pollfd(fd: open.contains($0) ? files[$0] : -1, events: Int16(POLLIN), revents: 0) }
            let left = end.timeIntervalSinceNow
            if left <= 0, !isLate {
                isLate = true
                late()
            }
            let n = poll(&polled, nfds_t(polled.count), isLate ? -1 : Int32(min(left * 1000 + 1, 1e9)))
            if n < 0, errno != EINTR { break }
            guard n > 0 else { continue }
            for i in polled.indices where polled[i].revents != 0 {
                let got = read(files[i], &buffer, buffer.count)
                if got > 0 { data[i].append(contentsOf: buffer[0..<got]) } else if got == 0 || errno != EINTR { open.remove(i) }
            }
        }
        return data
    }
}

/// Changes an agent's setup, through its own command wherever it has one.
public struct AgentTools: Sendable {
    public enum Tool: String, Sendable { case claude, grok, agy, codex }

    public let home: String
    public init(home: String? = nil) { self.home = home ?? AgentMonitorCore.home }

    static func folders(_ home: String) -> [String] {
        [home + "/.local/bin", home + "/.grok/bin", home + "/.claude/local", "/opt/homebrew/bin", "/usr/local/bin"]
    }
    public func path(_ t: Tool) -> String? {
        // The tools live in the real home folder even when a test uses another one.
        (Self.folders(home) + Self.folders(AgentMonitorCore.home)).map { $0 + "/" + t.rawValue }.first(
            where: FileManager.default.isExecutableFile)
    }

    func json(_ t: Tool, _ args: [String]) -> Any? {
        guard let p = path(t), let r = try? Program.run(p, args, home: home, timeout: 30), r.status == 0 else { return nil }
        return try? JSONSerialization.jsonObject(with: r.out)
    }

    @discardableResult
    func run(_ t: Tool, _ args: [String], stdin: Data? = nil) throws -> String {
        guard let p = path(t) else { throw ToolError("The \(t.rawValue) command is not installed.") }
        let r = try Program.run(p, args, home: home, stdin: stdin)
        let out = String(decoding: r.out, as: UTF8.self)
        let err = String(decoding: r.err, as: UTF8.self)
        guard r.status == 0 else {
            // Claude reports failures as one line of JSON.
            let line = out.split(separator: "\n").last.flatMap { PluginContents.object(Data($0.utf8)) }
            let said = [line?.str("message") ?? "", err, out].map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.first {
                !$0.isEmpty
            }
            throw ToolError(said.map { String($0.prefix(600)) } ?? "\(t.rawValue) stopped with status \(r.status).")
        }
        return out
    }

    static func checkName(_ s: String) throws {
        guard let f = s.unicodeScalars.first, CharacterSet.alphanumerics.contains(f), s.count <= 200,
            s.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) || "._-@ ".unicodeScalars.contains($0) })
        else { throw ToolError("“\(s.prefix(60))” is not a usable name.") }
    }

    // MARK: Changes to what is installed

    public func setEnabled(_ e: AgentExtension, _ on: Bool) throws {
        try Self.checkName(e.key)
        let verb = on ? "enable" : "disable"
        switch (e.client, e.kind) {
        case (.claudeCode, .plugin), (.claudeCode, .mod): try run(.claude, ["plugin", verb, e.key, "-s", "user", "--json"])
        case (.claudeCode, .skill):
            // Claude Code treats a skill missing from this setting as on.
            try JSONFile.set(home + "/.claude/settings.json", ["skillOverrides", e.key], on ? nil : "off")
        case (.grokCLI, .plugin): try run(.grok, ["plugin", verb, e.key])
        case (.grokCLI, .mcp): try run(.grok, ["mcp", verb, e.key])
        case (.antigravity, .plugin): try run(.agy, ["plugin", verb, e.key])
        case (.antigravity, .mcp): try run(.agy, ["mcp", verb, e.key])
        default: throw ToolError("\(e.client.name) has no way to turn this on or off from outside.")
        }
    }

    public func remove(_ e: AgentExtension) throws {
        try Self.checkName(e.key)
        switch (e.client, e.kind) {
        case (.claudeCode, .plugin), (.claudeCode, .mod): try run(.claude, ["plugin", "uninstall", e.key, "-s", "user", "--json"])
        case (.claudeCode, .mcp): try run(.claude, ["mcp", "remove", e.key, "-s", "user"])
        case (.grokCLI, .plugin): try run(.grok, ["plugin", "uninstall", e.key, "--confirm"])
        case (.grokCLI, .mcp): try run(.grok, ["mcp", "remove", e.key])
        case (.antigravity, .plugin): try run(.agy, ["plugin", "uninstall", e.key])
        case (.antigravity, .mcp): try run(.agy, ["mcp", "remove", e.key])
        case (.claudeDesktop, .mcp), (.grokDesktop, .mcp): try JSONFile.set(e.path, ["mcpServers", e.key], nil)
        case (_, .skill), (_, .subagent), (_, .command), (.grokDesktop, .plugin):
            // To the Trash, so it can be put back. A link is moved, not what it points to.
            try FileManager.default.trashItem(at: URL(fileURLWithPath: e.path), resultingItemURL: nil)
        default: throw ToolError("\(e.client.name) has no way to remove this from outside.")
        }
    }

    public func update(_ e: AgentExtension) throws -> String {
        try Self.checkName(e.key)
        switch e.client {
        case .claudeCode:
            let line = try run(.claude, ["plugin", "update", e.key, "-s", "user", "--json"]).split(separator: "\n").last
            return line.flatMap { PluginContents.object(Data($0.utf8)) }?.str("message") ?? "Updated."
        case .grokCLI: return try run(.grok, ["plugin", "update", e.key]).trimmingCharacters(in: .whitespacesAndNewlines)
        default: throw ToolError("\(e.client.name) updates its plugins itself.")
        }
    }

    // MARK: Plugin options

    public struct Option: Identifiable, Sendable {
        public let id: String, title: String, detail: String, isSecret: Bool, isOnOff: Bool, choices: [String], isRequired: Bool,
            isSet: Bool
        public var value: String
    }

    public func options(_ e: AgentExtension) throws -> [Option] {
        try Self.checkName(e.key)
        let o = PluginContents.object(Data(try run(.claude, ["plugin", "configure", e.key, "--json"]).utf8)) ?? [:]
        let set = Set(o["configured"] as? [String] ?? [])
        return o.obj("schema").map { k, v in
            let s = v as? JSON ?? [:]
            let secret = s.bool("sensitive")
            let choices = (o.obj("choices")[k] as? [Any] ?? []).map { ($0 as? JSON)?.str("value") ?? "\($0)" }
            return Option(
                id: k, title: s.str("title").isEmpty ? k : s.str("title"), detail: s.str("description"), isSecret: secret,
                isOnOff: s.str("type") == "boolean",
                choices: choices, isRequired: s.bool("required"), isSet: set.contains(k), value: secret ? "" : o.obj("inputs").str(k))
        }.sorted { $0.id < $1.id }
    }

    /// Sent through standard input, so a key never appears in the process list.
    public func save(options: [String: String], for e: AgentExtension) throws {
        try Self.checkName(e.key)
        try run(
            .claude, ["plugin", "configure", e.key, "--values-stdin", "--json"], stdin: try JSONSerialization.data(withJSONObject: options))
    }

    // MARK: MCP servers and skills

    public func add(_ s: MCPServer, to c: AgentClient) throws {
        try Self.checkName(s.name)
        guard !s.name.contains("@"), !s.name.contains(" ") else {
            throw ToolError("Server names can use letters, numbers, dots, dashes and underscores.")
        }
        guard !s.command.isEmpty || !s.url.isEmpty else { throw ToolError("Enter a command or an address.") }
        guard !ExtensionInventory(home: home).load(c).contains(where: { $0.kind == .mcp && $0.key == s.name && $0.isManaged }) else {
            throw ToolError("\(c.name) already has a server named \(s.name).")
        }
        switch c {
        case .claudeCode:
            try run(.claude, ["mcp", "add-json", s.name, "-", "-s", "user"], stdin: try JSONSerialization.data(withJSONObject: s.json))
        case .claudeDesktop:
            guard s.url.isEmpty else {
                throw ToolError(
                    "Claude Desktop's config file takes servers that run on this Mac. Add a web address in Claude, under Settings, Connectors."
                )
            }
            try JSONFile.set(home + "/Library/Application Support/Claude/claude_desktop_config.json", ["mcpServers", s.name], s.json)
        case .grokDesktop:
            var o = s.json
            o["type"] = nil
            try JSONFile.set(home + "/.cursor/mcp.json", ["mcpServers", s.name], o)
        case .grokCLI, .antigravity: try run(c == .grokCLI ? .grok : .agy, Self.addArguments(s, to: c))
        case .grokBot, .codex, .geminiCLI, .openCode, .copilotCLI, .cline, .aider: throw ToolError("\(c.name) can't be set up from here.")
        }
    }

    static func addArguments(_ s: MCPServer, to c: AgentClient) -> [String] {
        var a = ["mcp", "add"]
        if s.url.isEmpty {
            for (k, v) in s.env.sorted(by: { $0.key < $1.key }) { a += ["-e", "\(k)=\(v)"] }
            return a + [s.name, "--", s.command] + s.args
        }
        a += [c == .grokCLI ? "--transport" : "--type", "http"]
        for (k, v) in s.headers.sorted(by: { $0.key < $1.key }) { a += ["--header", "\(k): \(v)"] }
        return a + [s.name, s.url]
    }

    /// The full settings of a server, credentials included, for copying it to another agent.
    func server(_ e: AgentExtension) throws -> MCPServer {
        let i = ExtensionInventory(home: home)
        let found: Any? =
            switch e.client {
            case .claudeCode where e.path != home + "/.claude.json":
                (i.json("/.claude.json").obj("projects")[e.path] as? JSON)?.obj("mcpServers")[e.key]
            case .claudeCode: i.json("/.claude.json").obj("mcpServers")[e.key]
            case .grokCLI: (json(.grok, ["mcp", "list", "--json"]) as? [JSON] ?? []).first { $0.str("name") == e.key }
            default: PluginContents.object(FileManager.default.contents(atPath: e.path))?.obj("mcpServers")[e.key]
            }
        guard let o = found as? JSON else { throw ToolError("\(e.name) is no longer there.") }
        return MCPServer(name: e.key, o)
    }

    public static func canCopy(_ kind: ExtensionKind, to c: AgentClient) -> Bool {
        kind == .mcp ? ExtensionInventory.clients.contains(c) : kind == .skill && skillFolder(c) != nil
    }
    static func skillFolder(_ c: AgentClient) -> String? {
        switch c {
        case .claudeCode: "/.claude/skills"
        case .grokCLI: "/.grok/skills"
        case .grokDesktop: "/.cursor/skills"
        case .antigravity: "/.gemini/config/skills"
        case .claudeDesktop, .grokBot, .codex, .geminiCLI, .openCode, .copilotCLI, .cline, .aider: nil
        }
    }

    public func copy(_ e: AgentExtension, to c: AgentClient) throws {
        if e.kind == .mcp { return try add(try server(e), to: c) }
        guard e.kind == .skill, let dir = Self.skillFolder(c) else { throw ToolError("\(c.name) can't take a copy of this.") }
        // Many skills are links to a shared folder; copy what they point to.
        try copyFolder(URL(fileURLWithPath: e.path).resolvingSymlinksInPath(), into: dir, name: e.key, client: c)
    }

    func copyFolder(_ from: URL, into dir: String, name: String, client c: AgentClient) throws {
        try Self.checkName(name)
        let to = URL(fileURLWithPath: home + dir).appendingPathComponent(name)
        guard (try? FileManager.default.attributesOfItem(atPath: to.path)) == nil else { throw ToolError("\(c.name) already has \(name).") }
        try FileManager.default.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: from, to: to)
    }
}

/// Changes one value in a settings file and leaves the rest as it was, including the order.
enum JSONFile {
    static func set(_ path: String, _ keys: [String], _ value: Any?) throws {
        let url = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        let old = FileManager.default.contents(atPath: url.path)
        let text = old.map { String(decoding: $0, as: UTF8.self) } ?? "{}"
        guard let before = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? JSON else {
            throw ToolError("\(url.lastPathComponent) is not valid JSON, so it was left alone.")
        }
        // Foundation's writer sorts or shuffles keys; JavaScript's keeps their order.
        let js = JSContext()!
        js.evaluateScript(
            """
            function set(text, keys, value) {
              const root = JSON.parse(text); let at = root;
              for (const k of keys.slice(0, -1)) {
                if (!Object.hasOwn(at, k)) { if (value === null) return text; at[k] = {}; }
                at = at[k];
              }
              const last = keys[keys.length - 1];
              if (value === null) { delete at[last]; } else { at[last] = JSON.parse(value); }
              return JSON.stringify(root, null, 2) + "\\n";
            }
            """)
        let v = try value.map {
            String(decoding: try JSONSerialization.data(withJSONObject: $0, options: .fragmentsAllowed), as: UTF8.self)
        }
        guard let new = js.objectForKeyedSubscript("set").call(withArguments: [text, keys, v ?? NSNull()]), new.isString,
            let s = new.toString(),
            let after = try? JSONSerialization.jsonObject(with: Data(s.utf8)) as? JSON
        else { throw ToolError("\(url.lastPathComponent) could not be changed.") }
        // Everything except the one value must read back the same.
        guard NSDictionary(dictionary: without(before, keys[...])).isEqual(to: without(after, keys[...])) else {
            throw ToolError("\(url.lastPathComponent) holds values this app can't rewrite safely, so it was left alone.")
        }
        if let old {
            try backUp(old, name: url.lastPathComponent)
            guard FileManager.default.contents(atPath: url.path) == old else {
                throw ToolError("\(url.lastPathComponent) just changed. Try again.")
            }
        } else {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        let mode = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.posixPermissions] ?? 0o600
        try Data(s.utf8).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
    }

    private static func without(_ o: JSON, _ keys: ArraySlice<String>) -> JSON {
        var o = o
        guard let k = keys.first else { return o }
        if keys.count == 1 {
            o[k] = nil
            return o
        }
        let inner = without(o.obj(k), keys.dropFirst())
        // An emptied group and a missing one mean the same.
        if o[k] == nil || o[k] is JSON { o[k] = inner.isEmpty ? nil : inner }
        return o
    }

    /// Tests point this at a folder of their own.
    nonisolated(unsafe) static var backups = Store.defaultURL.deletingLastPathComponent().appendingPathComponent("backups")

    /// Settings can hold keys, so the copies are readable only by their owner.
    static func backUp(_ d: Data, name: String) throws {
        try FileManager.default.createDirectory(at: backups, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let stamp = Date().formatted(.iso8601.dateSeparator(.omitted).timeSeparator(.omitted))
        let to = backups.appendingPathComponent("\(stamp)-\(UUID().uuidString.prefix(4))-\(name)").path
        guard FileManager.default.createFile(atPath: to, contents: d, attributes: [.posixPermissions: 0o600]) else {
            throw ToolError("No backup could be made, so nothing was changed.")
        }
    }
}
