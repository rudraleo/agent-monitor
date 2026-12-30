import Foundation
import Testing

@testable import AgentMonitorCore

private func temporary(_ name: String) throws -> URL {
    let u = FileManager.default.temporaryDirectory.appendingPathComponent("agentmon-\(name)-\(UUID())")
    try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
    return u
}
private func write(_ s: String, _ u: URL, mode: Int = 0o644) throws {
    try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
    try s.write(to: u, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: u.path)
}

@Suite struct TaskTests {
    private func list(_ calls: [(String, String, String)]) -> String {
        TaskList.build(calls.map { TaskList.Call(tool: $0.0, input: $0.1, result: $0.2) })
            .map { "\($0.title):\($0.state == .done ? "x" : $0.state == .active ? ">" : "-")" }.joined(separator: " ")
    }

    @Test func aPlanMovesOnStepByStep() {
        let p = "mcp__ccd_turn__update_plan"
        let start = (
            p,
            #"{"items":[{"content":"a","status":"in_progress"},{"content":"b","status":"pending"},{"content":"c","status":"pending"},{"content":"d","status":"pending"}]}"#,
            ""
        )
        #expect(list([start]) == "a:> b:- c:- d:-")
        #expect(list([start, (p, #"{"advance":true}"#, "")]) == "a:x b:> c:- d:-")
        #expect(list([start, (p, #"{"done":[1,2],"start":4}"#, "")]) == "a:x b:x c:- d:>")
        #expect(list([start, (p, #"{"done":[1,2]}"#, "")]) == "a:x b:x c:> d:-")
        #expect(list([start] + Array(repeating: (p, #"{"advance":true}"#, ""), count: 6)) == "a:x b:x c:x d:x")
        #expect(list([start, (p, #"{"done":[9]}"#, ""), (p, "not json", "")]) == "a:> b:- c:- d:-")
    }

    @Test func numberedTasksAreCreatedChangedAndDeleted() {
        let make = { (n: Int, s: String) in
            ("TaskCreate", #"{"subject":"\#(s)","description":"see #99"}"#, "Task #\(n) created successfully: \(s)")
        }
        #expect(list([make(1, "a"), make(2, "b"), ("TaskUpdate", #"{"taskId":"1","status":"in_progress"}"#, "")]) == "a:> b:-")
        #expect(list([make(1, "a"), make(2, "b"), ("TaskUpdate", #"{"taskId":"1","status":"deleted"}"#, "")]) == "b:-")
        // A finished list makes way for the next piece of work.
        #expect(list([make(1, "a"), ("TaskUpdate", #"{"taskId":"1","status":"completed"}"#, ""), make(2, "b")]) == "b:-")
    }

    @Test func aMergeChangesOnlyWhatItNames() {
        let first = (
            "todo_write",
            #"{"merge":false,"todos":[{"id":"1","content":"a","status":"in_progress"},{"id":"2","content":"b","status":"pending"}]}"#, ""
        )
        #expect(list([first, ("todo_write", #"{"merge":true,"todos":[{"id":"1","status":"completed"}]}"#, "")]) == "a:x b:-")
        #expect(list([first, ("todo_write", #"{"merge":true,"todos":[{"id":"2","content":"B"}]}"#, "")]) == "a:> B:-")
        #expect(list([("TodoWrite", #"{"todos":[{"content":"z","status":"pending","activeForm":"Doing z"}]}"#, "")]) == "z:-")
    }
}

@Suite struct InsightTests {
    private func agent(_ id: String, _ from: Double, _ to: Double) -> SubagentRow {
        SubagentRow(
            id: id, type: "t", description: "", model: "", started: Date(timeIntervalSince1970: from),
            last: Date(timeIntervalSince1970: to), tokens: 0, cost: nil, toolCalls: 0)
    }

    @Test func subagentsAreGroupedByWhenTheyRan() {
        // The long one keeps its batch open past the gap after the short ones.
        let b = SubagentBatch.split([agent("d", 20_000, 20_010), agent("a", 0, 5000), agent("b", 10, 20), agent("c", 6000, 6100)])
        #expect(b.map { $0.agents.map(\.id) } == [["d"], ["a", "b", "c"]])
        #expect(b[1].atOnce == 2 && b[1].end.timeIntervalSince(b[1].start) == 6100)
        #expect(SubagentBatch.split([]).isEmpty)
    }

    @Test func toolOrderStaysWithinOneAgent() throws {
        let dir = try temporary("order")
        defer { try? FileManager.default.removeItem(at: dir) }
        func call(_ n: Int, _ tool: String) -> String {
            #"{"type":"assistant","timestamp":"2026-12-25T10:00:0\#(n).000Z","message":{"id":"m\#(n)","model":"claude-opus-5-6","content":[{"type":"tool_use","id":"t\#(n)","name":"\#(tool)","input":{}}],"usage":{"input_tokens":100,"cache_read_input_tokens":300,"output_tokens":1}}}"#
                + "\n"
        }
        try write(call(1, "Read") + call(3, "Edit") + call(5, "Bash"), dir.appendingPathComponent("projects/p/s1.jsonl"))
        try write(call(2, "Grep") + call(4, "Edit"), dir.appendingPathComponent("projects/p/s1/subagents/agent-a.jsonl"))
        let store = try Store(url: dir.appendingPathComponent("db/h.sqlite"))
        try Indexer(store: store, adapters: [ClaudeAdapter(root: dir.path + "/projects")]).update()
        let n = try store.neighbours(of: "Edit", since: .distantPast)
        #expect(Set(n.before) == [ToolStep(tool: "Read", calls: 1), ToolStep(tool: "Grep", calls: 1)])
        #expect(n.after == [ToolStep(tool: "Bash", calls: 1)])
        #expect(Set(try store.subagentTools(session: "claudeCode:s1").map(\.tool)) == ["Grep", "Edit"])
        #expect(try store.busyHours(since: .distantPast).map(\.calls) == [5])
        let f = try store.healthFacts(since: .distantPast)
        #expect(f.calls == 5 && f.failed == 0 && f.requests == 5 && f.input == 500 && f.cached == 1500)
    }

    @Test func healthIsTheAverageOfPartsThatCanBeMeasured() {
        #expect(Health.checks(.init(), open: [], unseen: 0).map(\.name) == ["Alerts"])
        var f = Health.Facts()
        (f.calls, f.failed, f.requests, f.input, f.cached) = (100, 10, 10, 20, 80)
        let c = Health.checks(f, open: [], unseen: 2)
        #expect(c.map(\.score) == [50, 100, 80, 60])
        #expect(Health.score(c) == 72)
        f.failed = 100
        #expect(Health.checks(f, open: [], unseen: 9).map(\.score) == [0, 100, 80, 0])
    }
}

@Suite struct EditingTests {
    private static let ownBackups: Void = {
        JSONFile.backups = FileManager.default.temporaryDirectory.appendingPathComponent("agentmon-backups")
    }()
    init() { Self.ownBackups }

    @Test func aFileChangedElsewhereIsNotOverwritten() throws {
        let dir = try temporary("edit")
        let tools = AgentTools(home: dir.path)
        defer { try? FileManager.default.removeItem(at: dir) }
        let real = dir.appendingPathComponent("real.md")
        let link = dir.appendingPathComponent("CLAUDE.md")
        try write("one", real, mode: 0o600)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        let f = try tools.open(link.path)
        try tools.save("two", to: f)
        // The link is still a link, and the file keeps its permissions.
        #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: link.path)) != nil)
        #expect(try String(contentsOf: real, encoding: .utf8) == "two")
        #expect(try FileManager.default.attributesOfItem(atPath: real.path)[.posixPermissions] as? Int == 0o600)
        #expect(throws: ToolError.self) { try tools.save("three", to: f) }
        #expect(try String(contentsOf: real, encoding: .utf8) == "two")
    }

    @Test func aMissingFileIsCreatedAndBrokenJSONIsRefused() throws {
        let dir = try temporary("new")
        let tools = AgentTools(home: dir.path)
        defer { try? FileManager.default.removeItem(at: dir) }
        let new = dir.path + "/.claude/CLAUDE.md"
        let f = try tools.open(new)
        #expect(!f.exists && f.text.isEmpty)
        try tools.save("Be brief.", to: f)
        #expect(try tools.open(new).text == "Be brief.")
        #expect(throws: ToolError.self) { try tools.save("again", to: f) }
        let keys = dir.appendingPathComponent("keybindings.json")
        try write("{}", keys)
        #expect(throws: ToolError.self) { try tools.save("{ nope", to: try tools.open(keys.path)) }
        #expect(try String(contentsOf: keys, encoding: .utf8) == "{}")
    }

    @Test func preferencesUseOnlyAcceptedValues() throws {
        let dir = try temporary("prefs")
        let tools = AgentTools(home: dir.path)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent(".claude/settings.json")
        try write(#"{"theme": "dark", "hooks": {"Stop": []}, "autoMemoryEnabled": false}"#, file)
        func p(_ id: String) -> ClaudePreference { tools.claudePreferences().first { $0.id == id }! }
        #expect(p("theme").value == .text("dark") && p("autoMemoryEnabled").value == .on(false) && p("effortLevel").value == nil)
        try tools.set(p("cleanupPeriodDays"), to: .number(90))
        try tools.set(p("theme"), to: nil)
        let o = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? NSDictionary)
        #expect(o == ["hooks": ["Stop": []], "autoMemoryEnabled": false, "cleanupPeriodDays": 90])
        #expect(throws: ToolError.self) { try tools.set(p("effortLevel"), to: .text("max")) }
        #expect(throws: ToolError.self) { try tools.set(p("cleanupPeriodDays"), to: .number(0)) }
    }

    @Test func memoryAndShortcutsAreListed() throws {
        let dir = try temporary("memory")
        defer { try? FileManager.default.removeItem(at: dir) }
        let project = dir.path + "/work/my.app"
        try write("x", URL(fileURLWithPath: project + "/CLAUDE.md"))
        try write("x", dir.appendingPathComponent("Documents/secret/CLAUDE.md"))
        try write(#"{"projects":{"\#(project)":{},"\#(dir.path)/Documents/secret":{}}}"#, dir.appendingPathComponent(".claude.json"))
        let encoded = project.replacingOccurrences(of: "[^A-Za-z0-9]", with: "-", options: .regularExpression)
        try write("---\ndescription: likes tabs\n---\n", dir.appendingPathComponent(".claude/projects/\(encoded)/memory/style.md"))
        try write(
            #"{"bindings":[{"context":"Chat","bindings":{"ctrl+e":"chat:externalEditor","ctrl+s":null}}]}"#,
            dir.appendingPathComponent(".claude/keybindings.json"))
        let all = ExtensionInventory(home: dir.path).load(.claudeCode)
        let memory = all.filter { $0.kind == .memory }
        #expect(ExtensionInventory.shortName("/a/x", among: ["/a/x", "/b/x"]) == "a/x")
        #expect(
            memory.map { "\($0.name)|\($0.origin)" }.sorted() == ["CLAUDE.md|Every project", "CLAUDE.md|my.app only", "style.md|my.app"])
        #expect(memory.first { $0.name == "style.md" }?.detail == "likes tabs")
        #expect(
            all.filter { $0.kind == .keybinding }.map { "\($0.name)=\($0.detail)" }.sorted() == [
                "ctrl+e=chat:externalEditor", "ctrl+s=Turned off",
            ])
    }
}

@Suite struct LaunchTests {
    /// Runs the real script with a stand-in agent that writes down what it was given.
    private func start(_ client: AgentClient, _ tool: String, prompt: String, resume: String?) throws -> [String] {
        let home = try temporary("launch")
        defer { try? FileManager.default.removeItem(at: home) }
        let folder = home.appendingPathComponent("it's $(touch nope) \"x\"")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try write(
            "#!/bin/sh\npwd > '\(home.path)/out'\nfor a in \"$@\"; do printf '[%s]\\n' \"$a\" >> '\(home.path)/out'; done\n",
            home.appendingPathComponent(".local/bin/\(tool)"), mode: 0o755)
        let script = try AgentLaunch(client: client, folder: folder.path, prompt: prompt, resume: resume).script(
            tools: AgentTools(home: home.path), in: home.appendingPathComponent("launch"))
        #expect(try FileManager.default.attributesOfItem(atPath: script.path)[.posixPermissions] as? Int == 0o700)
        let p = Process()
        p.executableURL = script
        p.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin"]
        try p.run()
        p.waitUntilExit()
        #expect(!FileManager.default.fileExists(atPath: script.path), "The script removes itself")
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty, "Nothing in the text was run")
        let out = try String(contentsOf: home.appendingPathComponent("out"), encoding: .utf8)
        let lines = out.split(separator: "\n", maxSplits: 1).map(String.init)
        #expect(lines[0].hasSuffix(folder.lastPathComponent))
        return lines.count > 1
            ? lines[1].trimmingCharacters(in: .newlines).components(separatedBy: "]\n[").map {
                $0.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
            } : []
    }

    @Test func textReachesTheAgentExactly() throws {
        let nasty = "--help; it's `touch nope` $(touch nope)\n\"two\" \\ lines"
        #expect(try start(.claudeCode, "claude", prompt: nasty, resume: nil) == ["--", nasty])
        #expect(try start(.grokCLI, "grok", prompt: "", resume: "abc-1") == ["--resume", "abc-1"])
        #expect(try start(.antigravity, "agy", prompt: nasty, resume: "abc") == ["--conversation", "abc", "--prompt-interactive=" + nasty])
        #expect(try start(.claudeCode, "claude", prompt: " ", resume: nil) == [])
    }

    @Test func badRequestsAreRefused() throws {
        let home = try temporary("refuse")
        let tools = AgentTools(home: home.path)
        defer { try? FileManager.default.removeItem(at: home) }
        try write("", home.appendingPathComponent(".local/bin/claude"), mode: 0o755)
        for l in [
            AgentLaunch(client: .claudeCode, folder: "/nowhere"), .init(client: .claudeCode, folder: ""),
            .init(client: .claudeDesktop, folder: home.path), .init(client: .claudeCode, folder: home.path, resume: "--dangerous"),
        ] {
            #expect(throws: ToolError.self) { try l.script(tools: tools, in: home) }
        }
    }
}

@Suite struct SourceBuildTests {
    @Test func aBuildSaysWhichCodeItIs() {
        let release = BuildInfo(["CFBundleShortVersionString": "0.3.0", "AMCommit": "c734abc"])
        #expect(!release.isDevelopment && release.label == "0.3.0 (c734abc)" && release.details == ["Commit c734abc"])
        let dev = BuildInfo(["CFBundleShortVersionString": "0.3.0", "AMCommit": "c734abc+", "AMBranch": "secret-plan", "AMBuilt": 0])
        #expect(dev.label == "0.3.0 (development build, c734abc+)")
        #expect(dev.details.prefix(2) == ["Development build", "secret-plan · c734abc+"] && dev.details.count == 3)
        #expect(
            BuildInfo(["CFBundleShortVersionString": "0.3.0", "AMCommit": "c734abc", "AMBranch": ""]).details == [
                "Development build", "c734abc",
            ])
        #expect(BuildInfo(["CFBundleShortVersionString": "0.3.0"]).label == "0.3.0")
    }

    @Test func aNewerSourceIsNoticedAndAFailedBuildSaysWhy() throws {
        let dir = try temporary("source")
        defer { try? FileManager.default.removeItem(at: dir) }
        try write("a", dir.appendingPathComponent("Sources/A/a.swift"))
        try write("echo 'x.swift:1: error: broken'; exit 1", dir.appendingPathComponent("Scripts/bundle.sh"))
        let info: [String: Any] = ["AMSourceFolder": dir.path, "AMBuilt": Int(Date().timeIntervalSince1970) + 5]
        #expect(try #require(SourceBuild(info)).hasChanged == false)
        #expect(SourceBuild(folder: dir.path, built: .now - 60).hasChanged)
        #expect(SourceBuild(["AMSourceFolder": "/nowhere", "AMBuilt": 1]) == nil && SourceBuild([:]) == nil)
        #expect(throws: ToolError("x.swift:1: error: broken")) { try SourceBuild(info)!.rebuild() }
    }

    @Test func theNewCopyReplacesTheOldOnlyAfterItQuits() async throws {
        let dir = try temporary("it's a swap")
        defer { try? FileManager.default.removeItem(at: dir) }
        let new = dir.appendingPathComponent("build/A.app")
        let old = dir.appendingPathComponent("Applications/A.app")
        let opened = dir.appendingPathComponent("opened")
        try write("new", new.appendingPathComponent("v"))
        try write("old", old.appendingPathComponent("v"))
        let opener = dir.appendingPathComponent("open")
        try write("#!/bin/sh\ncat \"$1/v\" > '\(opened.path.replacingOccurrences(of: "'", with: #"'\''"#))'\n", opener, mode: 0o755)
        let running = Process()
        running.executableURL = URL(fileURLWithPath: "/bin/sleep")
        running.arguments = ["30"]
        try running.run()
        try SourceBuild.reopen(new, at: old, after: running.processIdentifier, open: opener.path)
        try await Task.sleep(for: .milliseconds(600))
        #expect(try String(contentsOf: old.appendingPathComponent("v"), encoding: .utf8) == "old")
        running.terminate()
        for _ in 0..<50 where !FileManager.default.fileExists(atPath: opened.path) { try await Task.sleep(for: .milliseconds(100)) }
        try await Task.sleep(for: .milliseconds(100))
        #expect(try String(contentsOf: opened, encoding: .utf8) == "new")
    }
}
