import Foundation

/// Which version of each agent is the newest this Mac knows of. Nothing is asked for over the network and no agent is run:
/// it is what is installed, or a newer one that a session has recorded.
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
