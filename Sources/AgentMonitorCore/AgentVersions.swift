import Foundation

/// Which version of each agent is the newest this Mac knows of: what is installed, a newer one that a session has recorded,
/// or, if someone turned that on, what npm says. No agent is run to find out.
public enum AgentVersions {
    public static func isNewer(_ a: String, than b: String) -> Bool {
        a.compare(b, options: .numeric) == .orderedDescending && isVersion(a)
    }
    private static func isVersion(_ s: String) -> Bool { s.first?.isNumber == true }

    public static func newest(sessions: [SessionRow], installed: [AgentClient: String]) -> [AgentClient: String] {
        sessions.reduce(into: installed) { found, s in
            if isNewer(s.version, than: found[s.client] ?? "") { found[s.client] = s.version }
        }
    }

    /// The command of each agent whose sessions record a version.
    private static let commands: [AgentClient: String] = [
        .claudeCode: "claude", .codex: "codex", .copilotCLI: "copilot", .openCode: "opencode",
    ]

    // MARK: Asking npm

    /// The name each agent is published under. All come out there at the same time as elsewhere.
    static let packages: [AgentClient: String] = [
        .claudeCode: "@anthropic-ai/claude-code", .codex: "@openai/codex", .copilotCLI: "@github/copilot", .openCode: "opencode-ai",
    ]
    public static func isPublished(_ c: AgentClient) -> Bool { packages[c] != nil }

    static func address(_ package: String) -> URL {
        URL(string: "https://registry.npmjs.org/-/package/\(package.replacingOccurrences(of: "/", with: "%2f"))/dist-tags")!
    }

    /// Asks about the given agents only. What could not be found out is left out, unless that is everything.
    public static func online(_ clients: Set<AgentClient>, home: String? = nil) async throws -> [AgentClient: String] {
        let settings = (try? Data(contentsOf: URL(fileURLWithPath: (home ?? AgentMonitorCore.home) + "/.claude/settings.json")))
            .flatMap(PluginContents.object)
        let isStable = settings?.str("autoUpdatesChannel") == "stable"
        var found: [AgentClient: String] = [:]
        var problem: Error?
        for (client, package) in packages where clients.contains(client) {
            do {
                let data = try await Online.get(address(package), from: "npm")
                guard let v = published(data, isStable: isStable && client == .claudeCode) else {
                    throw ToolError("npm's answer could not be understood.")
                }
                found[client] = v
            } catch { problem = error }
        }
        if found.isEmpty, let problem { throw problem }
        return found
    }

    /// The version most people get. Claude Code has a slower one too, for those who chose it in its settings.
    static func published(_ data: Data, isStable: Bool = false) -> String? {
        guard let tags = PluginContents.object(data) else { return nil }
        return [isStable ? tags.str("stable") : "", tags.str("latest")].first { $0.isWhole(#"\d+\.\d+\.\d+"#) }
    }

    // MARK: What is installed

    public static func installed(folders: [String]? = nil) -> [AgentClient: String] {
        commands.compactMapValues { command in
            (folders ?? AgentTools.folders(home)).lazy.map { $0 + "/" + command }.first(where: FileManager.default.isExecutableFile)
                .flatMap(version(of:))
        }
    }

    /// Installers put the version in the name of the file or folder that the command links to, and npm beside it in `package.json`.
    static func version(of command: String) -> String? {
        let file = URL(fileURLWithPath: command).resolvingSymlinksInPath()
        var folder = file.deletingLastPathComponent()
        for _ in 0..<4 where file.pathComponents.contains("node_modules") && folder.lastPathComponent != "node_modules" {
            if let d = try? Data(contentsOf: folder.appendingPathComponent("package.json")), let o = PluginContents.object(d),
                isVersion(o.str("version"))
            {
                return o.str("version")
            }
            folder.deleteLastPathComponent()
        }
        guard !file.pathComponents.contains("node_modules") else { return nil }
        return file.pathComponents.suffix(4).reversed().first { $0.isWhole(#"\d+\.\d+\.\d+([-+.][0-9A-Za-z.]+)?"#) }
    }
}
