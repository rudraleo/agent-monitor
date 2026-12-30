import Foundation

/// Which agents this Mac has, so the app shows nothing about the others.
public enum Presence {
    /// What each agent leaves in the home folder, and its app if it has one.
    static func traces(_ c: AgentClient) -> (files: [String], apps: [String]) {
        switch c {
        case .claudeCode: ([".claude"], [])
        case .claudeDesktop: (["Library/Application Support/Claude"], ["Claude"])
        case .grokCLI: ([".grok"], [])
        case .grokDesktop: ([".cursor"], ["Grok Build", "Cursor"])
        case .grokBot: ([".grokbot"], ["Grok Bot"])
        case .antigravity: ([".gemini/antigravity", ".gemini/antigravity-cli"], ["Antigravity"])
        case .codex: ([".codex"], [])
        // Antigravity keeps its files in the same folder, so the folder alone says nothing.
        case .geminiCLI: ([".gemini/tmp"], [])
        case .openCode: ([".local/share/opencode"], [])
        case .copilotCLI: ([".copilot"], [])
        case .cline:
            (
                [".cline"]
                    + ["Code", "Code - Insiders", "Cursor", "Windsurf", "VSCodium"].map {
                        "Library/Application Support/\($0)/User/globalStorage/saoudrizwan.claude-dev"
                    }, []
            )
        // It leaves a file in each project only, so it is known by its sessions.
        case .aider: ([], [])
        }
    }

    /// The app whose icon stands for an agent, if it is on this Mac. A command-line tool has the icon of its maker's app.
    public static func app(of c: AgentClient) -> String? {
        let names =
            switch c {
            case .claudeCode: ["Claude"]
            case .codex: ["Codex", "ChatGPT"]
            case .grokCLI: ["Grok"]
            case .openCode: ["OpenCode"]
            default: traces(c).apps
            }
        return names.flatMap { ["/Applications/\($0).app", "\(home)/Applications/\($0).app"] }.first(
            where: FileManager.default.fileExists(atPath:))
    }

    /// With a home folder of its own, as in tests, this Mac's apps are not looked at.
    public static func found(home other: String? = nil) -> Set<AgentClient> {
        let home = other ?? AgentMonitorCore.home
        let folders = other == nil ? ["/Applications", home + "/Applications"] : [home + "/Applications"]
        return Set(
            AgentClient.allCases.filter { c in
                let t = traces(c)
                return (t.files.map { home + "/" + $0 } + t.apps.flatMap { a in folders.map { "\($0)/\(a).app" } }).contains(
                    where: FileManager.default.fileExists(atPath:))
            })
    }
}
