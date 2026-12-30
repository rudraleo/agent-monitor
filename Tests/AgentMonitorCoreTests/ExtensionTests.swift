import Foundation
import Testing

@testable import AgentMonitorCore

/// A home folder that belongs to one test.
private final class Home {
    let path = FileManager.default.temporaryDirectory.appendingPathComponent("agentmon-home-\(UUID())").path
    init() throws { try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true) }
    deinit { try? FileManager.default.removeItem(atPath: path) }
    func write(_ p: String, _ s: String) throws {
        let u = URL(fileURLWithPath: path + p)
        try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        try s.write(to: u, atomically: true, encoding: .utf8)
    }
    func read(_ p: String) -> String { String(decoding: FileManager.default.contents(atPath: path + p) ?? Data(), as: UTF8.self) }
}

@Suite struct ExtensionTests {
    private static let ownBackups: Void = {
        JSONFile.backups = FileManager.default.temporaryDirectory.appendingPathComponent("agentmon-backups")
    }()
    init() { Self.ownBackups }

    @Test func aSettingsEditKeepsEverythingElseAndItsOrder() throws {
        let h = try Home()
        try h.write("/s.json", #"{"zeta": 1, "alpha": {"b": [1.5, "x/y"], "a": null}, "mcpServers": {"one": {"command": "a"}}}"#)
        try JSONFile.set(h.path + "/s.json", ["mcpServers", "two"], ["command": "b"])
        let s = h.read("/s.json")
        #expect(s.range(of: "zeta")!.lowerBound < s.range(of: "alpha")!.lowerBound)
        #expect(s.contains("x/y") && s.contains(#""one""#) && s.contains(#""two""#))
        try JSONFile.set(h.path + "/s.json", ["mcpServers", "two"], nil)
        #expect(!h.read("/s.json").contains(#""two""#))
        try JSONFile.set(h.path + "/s.json", ["skillOverrides", "deploy"], "off")
        #expect(h.read("/s.json").contains(#""deploy": "off""#))
    }

    @Test func aSettingsFileThatCannotBeRewrittenSafelyIsLeftAlone() throws {
        let h = try Home()
        for text in ["{ not json", #"{"id": 12345678901234567890, "mcpServers": {}}"#] {
            try h.write("/s.json", text)
            #expect(throws: ToolError.self) { try JSONFile.set(h.path + "/s.json", ["mcpServers", "a"], ["command": "b"]) }
            #expect(h.read("/s.json") == text)
        }
    }

    @Test func credentialsAreNeverShown() {
        let s = MCPServer(
            name: "x",
            [
                "command": "npx",
                "args": [
                    "srv", "--api-key", "hunter2", "--token=abc", "GITHUB_TOKEN=ghp", "sk_0123456789abcdef0123456789abcdef",
                    "https://u:p@h.co/mcp?key=zzz",
                ], "env": ["MY_SECRET": "swordfish"],
            ])
        for secret in ["hunter2", "abc", "ghp", "sk_", "u:p", "zzz", "swordfish"] { #expect(!s.summary.contains(secret), "\(secret)") }
        #expect(s.summary.contains("MY_SECRET") && s.summary.contains("srv"))
        let remote = MCPServer(name: "y", ["url": "https://h.co/mcp", "headers": ["Authorization": "Bearer q1w2"]])
        #expect(!remote.summary.contains("q1w2"))
    }

    @Test func marketplaceAddressesAreCheckedAndMadeTheSame() throws {
        #expect(try Marketplace.address("owner/repo") == "https://github.com/owner/repo.git")
        #expect(try Marketplace.address(" https://github.com/owner/repo/ ") == "https://github.com/owner/repo.git")
        #expect(try Marketplace.address("git@host.co:a/b.git") == "git@host.co:a/b.git")
        for bad in [
            "", "repo", "--upload-pack=x/y", "ext::sh -c x/y", "http://github.com/a/b", "file:///etc/passwd", "https://u:p@github.com/a/b",
            "https://github.com/a/b/tree/main",
        ] {
            #expect(throws: ToolError.self, "\(bad)") { try Marketplace.address(bad) }
        }
    }

    @Test func aCatalogEntryCannotLeaveItsRepositoryOrPassOptions() {
        let m = "https://github.com/o/r.git"
        #expect(CatalogPlugin(["name": "a", "source": "./plugins/a"], marketplace: m)?.folder == "plugins/a")
        #expect(CatalogPlugin(["name": "a", "source": "./"], marketplace: m)?.folder == "")
        #expect(CatalogPlugin(["name": "a", "source": "../../etc"], marketplace: m)?.repo == "")
        #expect(
            CatalogPlugin(
                ["name": "a", "source": ["source": "url", "url": "https://github.com/x/y", "ref": "--upload-pack=x"]], marketplace: m)?.repo
                == "")
        #expect(CatalogPlugin(["name": "--trust", "source": "./"], marketplace: m) == nil)
        #expect(CatalogPlugin(["name": "../x", "source": "./"], marketplace: m) == nil)
        let sub = CatalogPlugin(
            [
                "name": "a",
                "source": ["source": "git-subdir", "url": "https://github.com/x/y.git", "path": "p", "ref": "v1", "sha": "abc"],
            ], marketplace: m)
        #expect(sub?.ref == "abc" && sub?.folder == "p" && sub?.repo == "https://github.com/x/y.git")
        // Made by running a command: listed, but there is nothing to fetch.
        #expect(CatalogPlugin(["name": "a", "source": ["source": "command", "command": "x"]], marketplace: m)?.repo == "")
    }

    @Test func aPluginsContentsComeFromItsFiles() {
        let files = [
            "skills/one/SKILL.md", ".agents/skills/one/SKILL.md", "agents/helper.md", "commands/go.md", "agents/README.md",
            "hooks/hooks.json", ".mcp.json", "extensions/skills/t/SKILL.md",
        ]
        let c = PluginContents(files: files) { f in
            Data((f == ".mcp.json" ? #"{"srv": {"command": "x"}}"# : #"{"modules": ["./r.tsx"], "hooks": {}}"#).utf8)
        }
        #expect(c.skills == ["one"] && c.subagents == ["helper"] && c.commands == ["go"] && c.mcp == ["srv"])
        #expect(c.hasMods && !c.hasHooks)
    }

    @Test func skillsAndServersCopyBetweenAgents() throws {
        let h = try Home()
        try h.write("/.agents/skills/demo/SKILL.md", "---\nname: demo\ndescription: >\n  Does one\n  thing\n---\n")
        try FileManager.default.createDirectory(atPath: h.path + "/.cursor/skills", withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            atPath: h.path + "/.cursor/skills/demo", withDestinationPath: "../../.agents/skills/demo")
        try h.write("/.cursor/mcp.json", #"{"mcpServers": {"srv": {"command": "run", "args": ["a"], "env": {"K": "v"}}}}"#)
        let tools = AgentTools(home: h.path)
        let all = ExtensionInventory(home: h.path).load(.grokDesktop)
        let skill = try #require(all.first { $0.kind == .skill && $0.origin == "Yours" })
        #expect(skill.detail == "Does one thing")
        try tools.copy(skill, to: .claudeCode)
        #expect(h.read("/.claude/skills/demo/SKILL.md").contains("Does one"))
        #expect(throws: ToolError.self) { try tools.copy(skill, to: .claudeCode) }
        try tools.copy(try #require(all.first { $0.kind == .mcp }), to: .claudeDesktop)
        #expect(h.read("/Library/Application Support/Claude/claude_desktop_config.json").contains(#""K": "v""#))
        #expect(
            AgentTools.addArguments(try tools.server(all.first { $0.kind == .mcp }!), to: .grokCLI) == [
                "mcp", "add", "-e", "K=v", "srv", "--", "run", "a",
            ])
    }

    @Test func aTypedServerIsReadLikeACommandLine() throws {
        let s = try MCPServer(name: " a ", typed: #"npx -y "my server" ''"#, values: "KEY=a=b\n\nTWO = x")
        #expect(s.name == "a" && s.command == "npx" && s.args == ["-y", "my server", ""] && s.env == ["KEY": "a=b", "TWO": "x"])
        let w = try MCPServer(name: "w", typed: "https://h.co/mcp", values: "Authorization: Bearer a:b")
        #expect(w.url == "https://h.co/mcp" && w.headers == ["Authorization": "Bearer a:b"])
        #expect(throws: ToolError.self) { try MCPServer(name: "x", typed: "run \"oops", values: "") }
        #expect(throws: ToolError.self) { try MCPServer(name: "x", typed: "run", values: "NOVALUE") }
    }

    /// Uses the network and the real commands, in a home folder of its own. Run with AGENTMON_LIVE=1.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTMON_LIVE"] != nil), arguments: Marketplaces.installable)
    func aPluginInstallsTurnsOffAndIsRemoved(_ c: AgentClient) throws {
        let h = try Home()
        let markets = Marketplaces(home: h.path, cache: URL(fileURLWithPath: h.path + "/cache"))
        let tools = AgentTools(home: h.path)
        let inventory = ExtensionInventory(home: h.path)
        let m = Marketplace(url: try Marketplace.address("GoogleChrome/modern-web-guidance"), name: "googlechrome")
        let p = try #require(try markets.catalog(m).plugins.first)
        #expect(try markets.contents(p).skills.contains("modern-web-guidance"))
        func installed() -> AgentExtension? { inventory.load(c).first { $0.name == p.name && $0.kind == .plugin } }
        #expect(installed() == nil)
        try markets.install(p, from: m, to: c)
        let e = try #require(installed())
        #expect(e.contents.skills.contains("modern-web-guidance"))
        if e.actions.contains(.toggle) {
            #expect(e.enabled == true)
            try tools.setEnabled(e, false)
            #expect(installed()?.enabled == false)
            try tools.setEnabled(e, true)
            #expect(installed()?.enabled == true)
        }
        // Grok Build's copy would go to the real Trash, so that one is only deleted with the test's folder.
        if c != .grokDesktop {
            try tools.remove(e)
            #expect(installed() == nil)
        }
        if c == .grokCLI || c == .antigravity {
            var s = MCPServer()
            s.name = "demo"
            s.command = "echo"
            s.args = ["-y", "hi"]
            s.env = ["A": "b"]
            try tools.add(s, to: c)
            let got = try #require(inventory.load(c).first { $0.key == "demo" })
            #expect(try tools.server(got) == s)
            try tools.setEnabled(got, false)
            #expect(inventory.load(c).first { $0.key == "demo" }?.enabled == false)
            try tools.remove(got)
            #expect(inventory.load(c).first { $0.key == "demo" } == nil)
        }
    }
}
