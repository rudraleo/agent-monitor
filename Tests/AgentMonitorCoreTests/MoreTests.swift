import CryptoKit
import Foundation
import GRDB
import Testing

@testable import AgentMonitorCore

private func temporary(_ name: String) throws -> URL {
    let u = FileManager.default.temporaryDirectory.appendingPathComponent("agentmon-\(name)-\(UUID())").resolvingSymlinksInPath()
    try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
    return u
}
private func write(_ s: String, _ path: String, mode: Int = 0o644) throws {
    try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    try s.write(toFile: path, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: path)
}
private func claudeLine(_ n: Int, model: String = "claude-opus-5-6", text: String = "secret reply") -> String {
    #"{"type":"user","timestamp":"2026-12-25T10:00:0\#(n).000Z","cwd":"/w/app","message":{"content":"secret prompt \#(n)"}}"# + "\n"
        + #"{"type":"assistant","timestamp":"2026-12-25T10:00:0\#(n).500Z","message":{"id":"m\#(n)","model":"\#(model)","content":[{"type":"text","text":"\#(text)"},{"type":"tool_use","id":"t\#(n)","name":"Bash","input":{"command":"secret command"}}],"usage":{"input_tokens":1000000,"cache_read_input_tokens":0,"output_tokens":0}}}"#
        + "\n"
}
private func cost(_ s: Store, _ model: String) throws -> Double? {
    try s.pool.read { try Double.fetchOne($0, sql: "SELECT SUM(cost) FROM usage WHERE model = ?", arguments: [model]) }
}

@Suite struct PriceTests {
    @Test func aSetPriceChangesPastAndFutureCostsAndCanBeUndone() throws {
        let dir = try temporary("price")
        let f = dir.path + "/p/x/s1.jsonl"
        defer { try? FileManager.default.removeItem(at: dir) }
        try write(claudeLine(1) + claudeLine(2, model: "mystery-1"), f)
        let store = try Store(url: dir.appendingPathComponent("db/h.sqlite"))
        let index = Indexer(store: store, adapters: [ClaudeAdapter(root: dir.path + "/p")])
        try index.update()
        #expect(try cost(store, "claude-opus-5-6") == 4 && cost(store, "mystery-1") == nil)
        try store.setPrice(Price(input: 7, write: 1, read: 1, output: 1), for: "mystery-1")
        try store.setPrice(Price(input: 1, write: 1, read: 1, output: 1), for: "claude-opus-5-6")
        #expect(try cost(store, "claude-opus-5-6") == 1 && cost(store, "mystery-1") == 7)
        let h = try #require(FileHandle(forWritingAtPath: f))
        try h.seekToEnd()
        try h.write(contentsOf: Data(claudeLine(3, model: "mystery-1").utf8))
        try h.close()
        try index.update()
        #expect(try cost(store, "mystery-1") == 14)
        #expect(try store.prices().first { $0.model == "claude-opus-5-6" }?.published?.input == 4)
        try store.setPrice(nil, for: "claude-opus-5-6")
        try store.setPrice(nil, for: "mystery-1")
        #expect(try cost(store, "claude-opus-5-6") == 4 && cost(store, "mystery-1") == nil)
        #expect(throws: ToolError.self) { try store.setPrice(Price(input: -1, write: 0, read: 0, output: 0), for: "x") }
        #expect(throws: ToolError.self) { try store.setPrice(Price(input: .nan, write: 0, read: 0, output: 0), for: "x") }
    }

    @Test func usageSavedWithoutAPriceIsFilledInOnce() throws {
        let dir = try temporary("fill")
        let url = dir.appendingPathComponent("h.sqlite")
        defer { try? FileManager.default.removeItem(at: dir) }
        let insert =
            "INSERT INTO usage(client,msg_id,session,agent,path,ts,model,input,cache_write,cache_read,output,thinking) VALUES ('antigravity',?,'s','','',1,?,1000000,0,1000000,1000000,0)"
        do {
            let s = try Store(url: url)
            try s.pool.write {
                try $0.execute(sql: insert, arguments: ["a", "gemini-4-neon-high"])
                try $0.execute(sql: insert, arguments: ["b", "who-knows"])
            }
        }
        let s = try Store(url: url)
        #expect(try cost(s, "gemini-4-neon-high") == 18.15 && cost(s, "who-knows") == nil)
        #expect(Pricing.published("gemini-4-hydrogen-tiered-high")?.output == 7.5)
    }
}

@Suite struct ProjectTitleTests {
    private func wake(_ text: String, from: String = "human") -> String {
        "<wake reason=\"mention\">\n  <project id=\"c\" type=\"project\">\n    <message trigger=\"true\" from=\"\(from)\" id=\"m\">\(text)</message>\n  </project>\n</wake>\n"
    }
    private func line(_ text: String, _ n: Int) throws -> String {
        let o: [String: Any] = ["type": "user", "timestamp": "2026-12-25T10:00:0\(n).000Z", "cwd": "/w/app", "message": ["content": text]]
        return String(decoding: try JSONSerialization.data(withJSONObject: o), as: UTF8.self) + "\n"
    }
    private func title(_ s: Store) throws -> String? { try s.pool.read { try String.fetchOne($0, sql: "SELECT title FROM sessions") } }

    @Test func onlyTheUsersWordsBecomeATitle() {
        #expect(Parse.claudeTitle("Fix it\nplease") == "Fix it")
        #expect(Parse.claudeTitle(wake("set up my mac")) == "set up my mac")
        #expect(Parse.claudeTitle(wake("\n it isn&#39;t &lt;b&gt; &amp;lt;\nmore")) == "it isn't <b> &lt;")
        #expect(Parse.claudeTitle(wake("from an agent", from: "agent")) == "")
        #expect(Parse.claudeTitle(String(wake("cut off here").prefix(110))).hasPrefix("cut"))
        #expect(Parse.claudeTitle("<relay from=\"coordinator\"><message from=\"human\">no</message></relay>") == "")
        #expect(Parse.claudeTitle("<task-notification>done</task-notification>") == "")
    }

    @Test func aProjectSessionIsNamedAndARealTitleStillWins() throws {
        let dir = try temporary("wake")
        let f = dir.path + "/p/x/s1.jsonl"
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try Store(url: dir.appendingPathComponent("db/h.sqlite"))
        let index = Indexer(store: store, adapters: [ClaudeAdapter(root: dir.path + "/p")])
        let lines = try line("<relay from=\"coordinator\">x</relay>", 1) + line(wake("set up my mac"), 2) + line(wake("done"), 3)
        try write(lines, f)
        try index.update()
        #expect(try title(store) == "set up my mac")
        try write(lines + #"{"type":"custom-title","customTitle":"Mac setup"}"# + "\n", f)
        try index.update()
        #expect(try title(store) == "Mac setup")
    }

    @Test func theTitleAPersonChoseStays() throws {
        let dir = try temporary("chosen")
        let f = dir.path + "/p/x/s1.jsonl"
        let url = dir.appendingPathComponent("db/h.sqlite")
        defer { try? FileManager.default.removeItem(at: dir) }
        func own(_ t: String) -> String { #"{"type":"custom-title","customTitle":"\#(t)"}"# + "\n" }
        let made = #"{"type":"ai-title","aiTitle":"Made up"}"# + "\n"
        do {
            let store = try Store(url: url)
            let index = Indexer(store: store, adapters: [ClaudeAdapter(root: dir.path + "/p")])
            try write(claudeLine(1) + made, f)
            try index.update()
            #expect(try title(store) == "Made up")
            // Claude Code writes both again and again, its own last.
            try write(claudeLine(1) + made + own("Mine") + made, f)
            try index.update()
            #expect(try title(store) == "Mine")
            // As an earlier version left it.
            try store.pool.write { db in
                var state = try JSONDecoder().decode(
                    FileState.self, from: try #require(try Data.fetchOne(db, sql: "SELECT state FROM files")))
                (state.title, state.titleIsChosen) = ("Made up", nil)
                try db.execute(sql: "UPDATE files SET state = ?", arguments: [try JSONEncoder().encode(state)])
                try db.execute(sql: "UPDATE sessions SET title = 'Made up'")
                try db.execute(sql: "DELETE FROM grdb_migrations WHERE identifier = 'v13'")
            }
        }
        let store = try Store(url: url)
        #expect(try title(store) == "Mine")
        try write(claudeLine(1) + made + own("Mine") + made + made, f)
        try Indexer(store: store, adapters: [ClaudeAdapter(root: dir.path + "/p")]).update()
        #expect(try title(store) == "Mine")
    }

    @Test func aSessionMovedToTheBackgroundIsNotWaitingForYou() throws {
        let dir = try temporary("moved")
        let now = Date()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try Store(url: dir.appendingPathComponent("db/h.sqlite"))
        for (i, n) in ["old", "new"].enumerated() { try write(claudeLine(i + 1), dir.path + "/p/x/\(n).jsonl") }
        try Indexer(store: store, adapters: [ClaudeAdapter(root: dir.path + "/p")]).update()
        let running = [1, 2].map {
            AgentProcess(
                pid: $0, ppid: 0, root: $0, name: "claude", role: "Agent", client: .claudeCode, cwd: "/w/app", started: now, cpu: 0,
                memory: 0, watts: 0, threads: 1)
        }
        let old = Live.Registered(pid: 1, sessionID: "old", status: "idle", started: now.timeIntervalSince1970, movedTo: "j")
        let new = Live.Registered(pid: 2, sessionID: "new", status: "busy", started: now.timeIntervalSince1970, job: "j")
        func rows(_ r: [Live.Registered]) throws -> [String: SessionRow] {
            Dictionary(
                uniqueKeysWithValues: Live.join(
                    sessions: try store.sessions(), processes: running, registry: r, hasRegistry: true, now: now
                ).sessions.map { ($0.nativeID, $0) })
        }
        let both = try rows([old, new])
        #expect(both["old"]?.status == .standby && both["old"]?.movedTo == "claudeCode:new" && both["old"]?.inBackground == false)
        #expect(both["new"]?.status == .working && both["new"]?.inBackground == true && both["new"]?.movedTo == nil)
        #expect(both["new"]?.parent == "claudeCode:old" && both["old"]?.parent == nil)
        // Once the other one is closed, this is where to go on.
        #expect(try rows([old])["old"]?.status == .idle)
    }

    @Test func aFinishedProjectSessionStandsByInsteadOfWaitingForYou() throws {
        let dir = try temporary("standby")
        let now = Date()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try Store(url: dir.appendingPathComponent("db/h.sqlite"))
        try write(claudeLine(1) + line(wake("set up my mac"), 2), dir.path + "/p/x/project.jsonl")
        try write(claudeLine(3) + line("<relay from=\"coordinator\">x</relay>", 4), dir.path + "/p/x/relayed.jsonl")
        try write(claudeLine(5) + line("what does <wake reason> mean?", 6), dir.path + "/p/x/own.jsonl")
        try Indexer(store: store, adapters: [ClaudeAdapter(root: dir.path + "/p")]).update()
        let ids = ["project", "relayed", "own"]
        let running = ids.enumerated().map { i, _ in
            AgentProcess(
                pid: Int32(i + 1), ppid: 0, root: Int32(i + 1), name: "claude", role: "Agent", client: .claudeCode, cwd: "/w/app",
                started: now, cpu: 0, memory: 0, watts: 0, threads: 1, session: nil)
        }
        func statuses(_ reported: String) throws -> [String: SessionStatus] {
            let r = ids.enumerated().map {
                Live.Registered(pid: Int32($0 + 1), sessionID: $1, status: reported, started: now.timeIntervalSince1970)
            }
            let rows = Live.join(sessions: try store.sessions(), processes: running, registry: r, now: now).sessions
            return Dictionary(uniqueKeysWithValues: rows.map { ($0.nativeID, $0.status) })
        }
        #expect(try statuses("idle") == ["project": .standby, "relayed": .standby, "own": .idle])
        #expect(try statuses("busy") == ["project": .working, "relayed": .working, "own": .working])
        let plan = try store.pool.read {
            try Row.fetchAll(
                $0,
                sql:
                    "EXPLAIN QUERY PLAN SELECT 1 FROM events p WHERE p.session = 's' AND p.agent = '' AND p.kind = 'prompt' AND substr(p.preview, 1, 6) IN ('<wake ', '<relay')"
            )
        }
        #expect("\(plan)".contains("events_project"))
    }

    @Test func untitledSessionsInTheHistoryAreNamedOnceAndStayNamed() throws {
        let dir = try temporary("rename")
        let f = dir.path + "/p/x/s1.jsonl"
        let url = dir.appendingPathComponent("db/h.sqlite")
        defer { try? FileManager.default.removeItem(at: dir) }
        let first = try line(wake("set up my mac"), 1)
        try write(first, f)
        do {
            let s = try Store(url: url)
            try Indexer(store: s, adapters: [ClaudeAdapter(root: dir.path + "/p")]).update()
            // As an earlier version left it.
            try s.pool.write { db in
                let data = try #require(try Data.fetchOne(db, sql: "SELECT state FROM files"))
                var state = try JSONDecoder().decode(FileState.self, from: data)
                state.title = ""
                try db.execute(sql: "UPDATE files SET state = ?", arguments: [try JSONEncoder().encode(state)])
                try db.execute(sql: "UPDATE sessions SET title = 'Untitled session'")
                try db.execute(sql: "DELETE FROM grdb_migrations WHERE identifier = 'v7'")
            }
        }
        let s = try Store(url: url)
        #expect(try title(s) == "set up my mac")
        try write(first + line(wake("done"), 2), f)
        try Indexer(store: s, adapters: [ClaudeAdapter(root: dir.path + "/p")]).update()
        #expect(try title(s) == "set up my mac")
    }
}

@Suite struct ReportTests {
    private func history(_ dir: URL) throws -> URL {
        try write(claudeLine(1) + #"{"type":"custom-title","customTitle":"secret title"}"# + "\n", dir.path + "/p/x/s1.jsonl")
        let url = dir.appendingPathComponent("db/h.sqlite")
        let s = try Store(url: url)
        try Indexer(store: s, adapters: [ClaudeAdapter(root: dir.path + "/p")]).update()
        try s.record([
            FiredAlert(ts: .now, kind: .needsYou, key: "k", session: "claudeCode:s1", title: "secret title", body: "secret command")
        ])
        return url
    }

    @Test func theHistoryCanBeReadWhileNothingElseHasItOpen() throws {
        let dir = try temporary("closed")
        defer { try? FileManager.default.removeItem(at: dir) }
        // A copy without the files beside it, as SQLite leaves it when the last program closes it.
        let url = try history(dir)
        let alone = dir.appendingPathComponent("alone/h.sqlite")
        try FileManager.default.createDirectory(at: alone.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Store(url: url).pool.writeWithoutTransaction { try $0.execute(sql: "VACUUM INTO ?", arguments: [alone.path]) }
        try FileManager.default.copyItem(
            at: dir.appendingPathComponent("db/conversations.sqlite"),
            to: alone.deletingLastPathComponent().appendingPathComponent("conversations.sqlite"))
        do {
            let q = try DatabaseQueue(path: alone.path)
            try q.writeWithoutTransaction { try $0.execute(sql: "PRAGMA journal_mode = WAL") }
            try q.close()
        }
        for end in ["-wal", "-shm"] { try? FileManager.default.removeItem(atPath: alone.path + end) }
        let store = try Store(reading: alone)
        #expect(try store.sessions().map(\.title) == ["secret title"])
        #expect(throws: (any Error).self) { try store.pool.write { try $0.execute(sql: "DELETE FROM sessions") } }
    }

    @Test func nothingSaidIsSharedUnlessAllowed() throws {
        let dir = try temporary("mcp")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = try history(dir)
        let store = try Store(reading: url)
        func ask(_ s: HistoryServer, _ method: String, _ params: [String: Any] = [:]) throws -> NSDictionary {
            let d = try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": 7, "method": method, "params": params])
            let a = try #require(s.answer(d))
            #expect(!a.contains(10), "One message is one line")
            return try #require(try JSONSerialization.jsonObject(with: a) as? NSDictionary)
        }
        let closed = HistoryServer(store: store, includesText: false)
        let open = HistoryServer(store: store, includesText: true)
        let old: [String: Any] = ["days": 3650]
        for r in Reports.all {
            var args = old
            args["query"] = "secret"
            args["session"] = "claudeCode:s1"
            let a = "\(try ask(closed, "tools/call", ["name": r.name, "arguments": args]))"
            #expect(!a.contains("secret"), "\(r.name)")
            #expect(a.contains("isError") == r.showsText)
        }
        #expect("\(try ask(open, "tools/call", ["name": "search", "arguments": ["query": "SECRET COMMAND"]]))".contains("secret command"))
        #expect("\(try ask(open, "tools/call", ["name": "sessions", "arguments": old]))".contains("secret title"))
        let names = { (s: HistoryServer) in ((try ask(s, "tools/list")["result"] as? NSDictionary)?["tools"] as? [NSDictionary])?.count }
        #expect(try names(closed) == 8 && names(open) == 12)
        #expect(
            (try ask(closed, "initialize", ["protocolVersion": "2025-03-26"])["result"] as? NSDictionary)?["protocolVersion"] as? String
                == "2025-03-26")
        #expect((try ask(closed, "nope")["error"] as? NSDictionary)?["code"] as? Int == -32601)
        #expect(closed.answer(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8)) == nil)
        #expect(closed.answer(Data("junk".utf8)) != nil)
        // It cannot write, whatever is asked of it.
        #expect(throws: (any Error).self) { try store.setPrice(nil, for: "x") }
        #expect(throws: ToolError.self) { try Store(reading: dir.appendingPathComponent("none.sqlite")) }
    }

    @Test func reportsAddUpAndRefuseNonsense() throws {
        let dir = try temporary("reports")
        defer { try? FileManager.default.removeItem(at: dir) }
        let r = Reports(store: try Store(reading: try history(dir)), includesText: true)
        #expect(try r.run("overview", ["days": 3650]).rows[0]["cost_usd"] as? Double == 4)
        #expect(try r.run("usage", ["days": "3650", "by": "day"]).rows.count == 1)
        #expect(try r.run("sessions", ["days": 3650, "sort": "cost", "limit": -5]).rows.count == 1)
        for bad in [("nope", [:]), ("sessions", ["sort": "x; DROP TABLE"]), ("search", ["query": " "]), ("conversation", ["session": "x"])]
            as [(String, [String: Any])]
        {
            #expect(throws: ToolError.self) { try r.run(bad.0, bad.1) }
        }
        for v in [Double.infinity, 1e300, -1e300] { _ = try r.run("overview", ["days": v]) }
    }
}

@Suite struct MarkdownTests {
    @Test func theUsualBlocksAreFound() {
        let b = Markdown.blocks(
            "# Title\nOne\ntwo\n\n- a\n  more\n  - b\n3. c\n> q\n> r\n\n---\n| h | i |\n|---|:-:|\n| 1 | a\\|b |\n| 2 |\n\n```swift\nlet x = 1\n\n  y\n```\nend"
        )
        #expect(
            b == [
                .heading(1, "Title"), .paragraph("One\ntwo"), .item(depth: 0, marker: "•", text: "a\nmore"),
                .item(depth: 1, marker: "•", text: "b"), .item(depth: 0, marker: "3.", text: "c"),
                .quote("q\nr"), .rule, .table(header: ["h", "i"], rows: [["1", "a|b"], ["2", ""]]),
                .code(language: "swift", text: "let x = 1\n\n  y"), .paragraph("end"),
            ])
        // Text that only looks like Markdown, and code that never ends.
        #expect(Markdown.blocks("#hash\n1.5 is a number\na | b\n-5") == [.paragraph("#hash\n1.5 is a number\na | b\n-5")])
        #expect(Markdown.blocks("```\nopen") == [.code(language: "", text: "open")])
        #expect(Markdown.blocks("").isEmpty)
    }

    @Test func colouringNeverChangesTheCode() {
        for (l, c) in [
            ("swift", "let s = \"a \\\" b\" // don't\n/* x */ return 0x1F"), ("python", "# c\nx = 'it' + f\"#\""),
            ("sql", "SELECT 1 -- it's"), ("bash", "echo \"unclosed\nfi"), ("js", "`a\nb` /* open"), ("", "if x"), ("json", "{\"a\": \"\\"),
        ] {
            #expect(CodeTokens.runs(c, language: l).map(\.text).joined() == c)
        }
        #expect(
            CodeTokens.runs("return \"x\" // y", language: "swift").filter { $0.kind != .plain }.map(\.kind) == [
                .keyword, .string, .comment,
            ])
        #expect(CodeTokens.runs("don't return", language: "swift").contains { $0.kind == .string } == false)
    }
}

@Suite struct MoreAdapterTests {
    @Test func codexSessionsAreRead() throws {
        let dir = try temporary("codex")
        let id = "0199a213-81c0-7800-8aa1-bbab2a035a53"
        defer { try? FileManager.default.removeItem(at: dir) }
        func line(_ s: Int, _ type: String, _ payload: String) -> String {
            #"{"timestamp":"2026-12-25T10:00:\#(s).000Z","type":"\#(type)","payload":\#(payload)}"# + "\n"
        }
        let count =
            #"{"type":"token_count","info":{"total_token_usage":{"total_tokens":1100},"last_token_usage":{"input_tokens":1000,"cached_input_tokens":800,"output_tokens":100,"reasoning_output_tokens":40,"total_tokens":1100},"model_context_window":272000}}"#
        try write(
            line(
                10, "session_meta",
                #"{"id":"\#(id)","cwd":"/w/app","cli_version":"1.2","originator":"codex_cli_rs","git":{"branch":"main"}}"#)
                + line(11, "turn_context", #"{"model":"gpt-x","effort":"high","approval_policy":"on-request"}"#)
                + line(
                    12, "response_item",
                    #"{"type":"message","role":"user","content":[{"type":"input_text","text":"<environment_context>x</environment_context>"}]}"#
                )
                + line(13, "response_item", #"{"type":"message","role":"user","content":[{"type":"input_text","text":"Fix it"}]}"#)
                + line(14, "event_msg", #"{"type":"user_message","message":"Fix it"}"#)
                + line(
                    15, "response_item",
                    #"{"type":"function_call","name":"shell","arguments":"{\"command\":[\"ls\",\"-l\"]}","call_id":"c1"}"#)
                + line(
                    16, "response_item",
                    #"{"type":"function_call_output","call_id":"c1","output":"{\"output\":\"boom\",\"metadata\":{\"exit_code\":2}}"}"#)
                + line(
                    17, "response_item", #"{"type":"function_call","name":"exec_command","arguments":"{\"cmd\":\"pwd\"}","call_id":"c2"}"#)
                + line(
                    18, "response_item",
                    #"{"type":"function_call_output","call_id":"c2","output":"Process exited with code 0\nOutput:\n/w"}"#)
                + line(19, "event_msg", count) + line(20, "event_msg", count)
                + line(21, "response_item", #"{"type":"message","role":"assistant","content":[{"type":"output_text","text":"Done"}]}"#),
            dir.path + "/s/2026/12/25/rollout-2026-12-25T10-00-00-\(id).jsonl")
        let store = try Store(url: dir.appendingPathComponent("db/h.sqlite"))
        try Indexer(store: store, adapters: [CodexAdapter(root: dir.path + "/s")]).update()
        let s = try #require(try store.sessions().first)
        #expect(
            s.id == "codex:\(id)" && s.title == "Fix it" && s.cwd == "/w/app" && s.model == "gpt-x" && s.effort == "high"
                && s.branch == "main")
        #expect(s.contextTokens == 1100 && s.contextWindow == 272_000 && s.tokensIn == 200 && s.tokensCached == 800 && s.tokensOut == 100)
        let e = try store.events(.init()).reversed()
        #expect(
            e.map { "\($0.kind.rawValue) \($0.title) \($0.status)" } == [
                "prompt Fix it ", "tool ls -l error", "tool pwd ok", "reply Done ",
            ])
        let call = try #require(e.first { $0.title == "ls -l" })
        #expect(store.detail(call).output == "boom" && store.detail(call).input.contains("\"ls\""))
        #expect(e.last.map { store.detail($0).input } == "Done")
    }

    @Test func cursorAndWorkflowFilesAreRead() throws {
        let dir = try temporary("cursor")
        defer { try? FileManager.default.removeItem(at: dir) }
        try write(
            #"{"role":"user","message":{"content":[{"type":"text","text":"<user_query>\nHi\n</user_query>"}]}}"# + "\n"
                + #"{"role":"assistant","message":{"content":[{"type":"text","text":"Yo"},{"type":"tool_use","name":"Shell","input":{"command":"ls"}}]}}"#
                + "\n", dir.path + "/c/w-app/agent-transcripts/abc/abc.jsonl")
        try write(claudeLine(1), dir.path + "/p/x/s1.jsonl")
        try write(claudeLine(2), dir.path + "/p/x/s1/subagents/workflows/wf_ab-1/agent-a1.jsonl")
        try write(
            #"{"workflowName":"review","workflowProgress":[{"type":"workflow_agent","agentId":"a1","label":"bugs","phaseTitle":"Find"}]}"#,
            dir.path + "/p/x/s1/workflows/wf_ab-1.json")
        try write(claudeLine(3), dir.path + "/p/x/s1/subagents/workflows/wf_cd-2/agent-b1.jsonl")
        try write("", dir.path + "/p/x/s1/workflows/scripts/sweep-wf_cd-2.js")
        let store = try Store(url: dir.appendingPathComponent("db/h.sqlite"))
        try Indexer(store: store, adapters: [ClaudeAdapter(root: dir.path + "/p"), CursorAdapter(root: dir.path + "/c")]).update()
        let cursor = try #require(try store.sessions().first { $0.client == .grokDesktop })
        #expect(cursor.title == "Hi" && cursor.toolCalls == 1 && cursor.toolErrors == 0)
        #expect(
            Set(try store.subagents(session: "claudeCode:s1").map { "\($0.type)|\($0.description)" }) == [
                "Workflow: review|Find: bugs", "Workflow: sweep|",
            ])
        // What workflow agents used counts toward the session that started them.
        #expect(try store.sessions().first { $0.id == "claudeCode:s1" }?.cost == 12)
    }
}

@Suite struct MachineTests {
    @Test func onlyConversationsAreCopiedAndTheyCanBeForgotten() throws {
        let dir = try temporary("machines")
        let far = dir.path + "/far"
        let root = dir.path + "/machines"
        defer { try? FileManager.default.removeItem(at: dir) }
        try write(claudeLine(1), far + "/.claude/projects/x/s1.jsonl")
        try write(claudeLine(2), far + "/.claude/projects/x/s1/subagents/agent-a.jsonl")
        try write("private", far + "/.claude/projects/x/notes.key")
        try write("private", far + "/.claude/settings.json")
        // Real rsync, with the far folder in place of a host.
        try write(
            "#!/bin/bash\na=()\nfor x in \"$@\"; do case \"$x\" in me@far:*) a+=(\"\(far)/${x#me@far:}\");; -e|/usr/bin/ssh*) ;; *) a+=(\"$x\");; esac; done\nexec /usr/bin/rsync \"${a[@]}\"\n",
            dir.path + "/rsync", mode: 0o755)
        var m = Machine()
        m.host = "me@far"
        let machines = Machines(root: root, rsync: dir.path + "/rsync")
        try machines.sync(m)
        let copied = FileManager.default.enumerator(atPath: root)!.compactMap { $0 as? String }.filter { $0.contains(".") }.map {
            ($0 as NSString).lastPathComponent
        }
        #expect(Set(copied) == ["s1.jsonl", "agent-a.jsonl"])
        let store = try Store(url: dir.appendingPathComponent("db/h.sqlite"))
        let index = Indexer(store: store, adapters: [])
        index.include([m], in: machines)
        try index.update()
        let s = try #require(try store.sessions().first)
        #expect(s.machine == m.id.uuidString && s.cost == 8)
        // A process here in a folder of the same name is not that session's.
        let p = AgentProcess(
            pid: 5, ppid: 1, root: 5, name: "claude", role: "Agent", client: .claudeCode, cwd: "/w/app", started: .distantPast, cpu: 0,
            memory: 0, watts: 0, threads: 1)
        #expect(Live.join(sessions: [s], processes: [p], registry: [], now: .now).sessions[0].pid == nil)
        // More is added there; the next copy picks up only that.
        let h = try #require(FileHandle(forWritingAtPath: far + "/.claude/projects/x/s1.jsonl"))
        try h.seekToEnd()
        try h.write(contentsOf: Data(claudeLine(3).utf8))
        try h.close()
        try machines.sync(m)
        try index.update()
        #expect(try store.sessions().first?.cost == 12)
        try store.remove(m, from: machines)
        #expect(try store.sessions().isEmpty && !FileManager.default.fileExists(atPath: machines.folder(m)))
        #expect(
            try store.pool.read {
                try Int.fetchOne(
                    $0,
                    sql:
                        "SELECT (SELECT COUNT(*) FROM events) + (SELECT COUNT(*) FROM usage) + (SELECT COUNT(*) FROM files) + (SELECT COUNT(*) FROM agents)"
                )
            } == 0)
        #expect(FileManager.default.fileExists(atPath: far + "/.claude/projects/x/s1.jsonl"))
    }

    @Test func hostsThatCouldBeOptionsAreRefused() throws {
        for bad in ["", "-oProxyCommand=x", "a b", "a;b", "a:b", "$(x)", "a\n"] {
            #expect(throws: ToolError.self, "\(bad)") { try Machine.check(bad) }
        }
        for good in ["mini", "me@mini.local", "me@192.168.1.20"] { try Machine.check(good) }
    }
}

@Suite struct NewAlertTests {
    private func session(_ status: SessionStatus, quiet: Double, tokens: Int = 0) -> SessionRow {
        let t = Date(timeIntervalSince1970: 1_000_000 - quiet * 60)
        var s = SessionRow(
            id: "claudeCode:a", client: .claudeCode, nativeID: "a", title: "A", cwd: "", model: "", branch: "", version: "", entrypoint: "",
            permissionMode: "", effort: "", started: t, last: t, lastActivity: t, contextTokens: 0, contextWindow: 0, compactions: 0)
        (s.status, s.tokensIn) = (status, tokens)
        return s
    }
    private func fire(_ e: inout AlertEngine, _ s: SessionRow, _ set: AlertSettings, at: Double = 0) -> [AlertKind] {
        let now = Date(timeIntervalSince1970: 1_000_000 + at)
        return e.evaluate(
            AlertEngine.readings(sessions: [s], processes: [], costToday: BillingSplit(), settings: set, now: now), settings: set, now: now
        ).map(\.kind)
    }

    @Test func waitingAndTokensAreOffUntilChosenAndToldOnce() throws {
        var e = AlertEngine()
        var set = AlertSettings()
        let s = session(.idle, quiet: 31, tokens: 200_000_000)
        #expect(fire(&e, s, set).isEmpty)
        // Settings saved before these existed don't switch them on.
        let old = try JSONDecoder().decode(AlertSettings.self, from: Data(#"{"enabled":["cpu"],"known":["cpu"]}"#.utf8))
        #expect(!old.enabled.contains(.waiting) && !old.enabled.contains(.tokens) && old.enabled.contains(.needsYou))
        set.enabled.formUnion([.waiting, .tokens])
        #expect(try JSONDecoder().decode(AlertSettings.self, from: JSONEncoder().encode(set)) == set)
        #expect(Set(fire(&e, s, set)) == [.waiting, .tokens])
        for t in stride(from: 100.0, to: 9000, by: 100) { #expect(fire(&e, s, set, at: t).isEmpty) }
        #expect(fire(&e, session(.working, quiet: 40), set).isEmpty)
        #expect(fire(&e, session(.idle, quiet: 5000), set).isEmpty, "Left alone long ago")
    }
}

@Suite struct SignedDeliveryTests {
    @Test func theSignatureCanBeCheckedByTheReceiver() throws {
        var r = try WebhookMessage(testAt: .now).request(.other, URL(string: "https://x.co/a")!)
        let key = WebhookSender.newSecret()
        #expect(key.count == 64 && key != WebhookSender.newSecret())
        WebhookSender.sign(&r, with: key, at: Date(timeIntervalSince1970: 1700))
        let mac = try #require(r.value(forHTTPHeaderField: "X-Agent-Monitor-Signature"))
        let p = Process()
        let i = Pipe()
        let o = Pipe()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
        p.arguments = ["dgst", "-sha256", "-hmac", key]
        (p.standardInput, p.standardOutput) = (i, o)
        try p.run()
        i.fileHandleForWriting.write(Data("1700.".utf8) + (r.httpBody ?? Data()))
        try i.fileHandleForWriting.close()
        #expect(String(decoding: o.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).contains(mac.dropFirst(7)))
    }

    @Test func deliveriesAreKeptAndTrimmed() throws {
        let dir = try temporary("deliveries")
        defer { try? FileManager.default.removeItem(at: dir) }
        let s = try Store(url: dir.appendingPathComponent("h.sqlite"))
        let id = UUID()
        for i in 1...1005 { try s.record(delivery: "\(i)", to: id, attempts: 3, problem: i % 2 == 0 ? "no" : nil) }
        let d = try s.deliveries(limit: 2000)
        #expect(d.count == 1000 && d[0].title == "1005" && d[0].problem == nil && d[1].problem == "no" && d[0].webhook == id)
    }
}

@Suite struct LiveRunTests {
    private final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var lines: [String] = []
        var question: LiveRun.Question?
        func add(_ s: String) { lock.withLock { lines.append(s) } }
        var all: [String] { lock.withLock { lines } }
        func wait(_ s: String) async throws {
            for _ in 0..<100 where !all.contains(where: { $0.hasPrefix(s) }) { try await Task.sleep(for: .milliseconds(50)) }
        }
    }

    @Test func itAsksWaitsAndPassesOnTheAnswer() async throws {
        let dir = try temporary("run")
        let log = Log()
        defer { try? FileManager.default.removeItem(at: dir) }
        try write(
            """
            #!/usr/bin/python3 -I
            import sys, json
            def out(o): print(json.dumps(o), flush=True)
            open(sys.path[0] + '/args' if False else '\(dir.path)/args', 'w').write('\\n'.join(sys.argv[1:]))
            out({'type': 'system', 'subtype': 'init', 'session_id': 'abc'})
            json.loads(sys.stdin.readline())
            for t in ('Hel', 'lo'): out({'type': 'stream_event', 'parent_tool_use_id': None, 'event': {'type': 'content_block_delta', 'delta': {'type': 'text_delta', 'text': t}}})
            out({'type': 'control_request', 'request_id': 'r1', 'request': {'subtype': 'can_use_tool', 'tool_name': 'Bash', 'input': {'command': 'ls'}}})
            a = json.loads(sys.stdin.readline())['response']
            out({'type': 'result', 'is_error': False, 'total_cost_usd': 0.5, 'result': ''})
            open('\(dir.path)/answer', 'w').write(json.dumps(a))
            sys.stdin.read()
            """, dir.path + "/.local/bin/claude", mode: 0o755)
        var l = AgentLaunch(client: .claudeCode, folder: dir.path, resume: "old-1")
        (l.model, l.effort, l.mode) = ("opus", "high", "plan")
        let run = try LiveRun(l, tools: AgentTools(home: dir.path)) { e in
            switch e {
            case .started(let s): log.add("started \(s)")
            case .text(let t): log.add("text \(t)")
            case .asks(let q):
                log.question = q
                log.add("asks \(q.tool)")
            case .turnDone(let c, let p): log.add("done \(c ?? 0) \(p ?? "")")
            case .ended(let p): log.add("ended \(p ?? "")")
            default: break
            }
        }
        run.send("hi")
        try await log.wait("asks")
        try await Task.sleep(for: .milliseconds(200))
        #expect(log.all == ["started abc", "text Hel", "text lo", "asks Bash"], "Nothing goes on before the answer")
        let q = try #require(log.question)
        run.answer(q, allow: true)
        run.answer(q, allow: false)
        try await log.wait("done")
        run.stop()
        try await log.wait("ended")
        #expect(log.all.suffix(2) == ["done 0.5 ", "ended "])
        let a = try JSONSerialization.jsonObject(with: Data(contentsOf: dir.appendingPathComponent("answer"))) as? NSDictionary
        #expect(a == ["subtype": "success", "request_id": "r1", "response": ["behavior": "allow", "updatedInput": ["command": "ls"]]])
        let args = try String(contentsOf: dir.appendingPathComponent("args"), encoding: .utf8).components(separatedBy: "\n")
        #expect(args.suffix(8) == ["--model", "opus", "--effort", "high", "--permission-mode", "plan", "--resume", "old-1"])
    }

    @Test func startOptionsAreCheckedAndNeverSkipPermissions() throws {
        for c in AgentLaunch.clients {
            #expect(
                !AgentLaunch.modes(c).contains {
                    $0.value.localizedCaseInsensitiveContains("bypass") || $0.value == "dontAsk" || $0.value == "never"
                })
        }
        func make(_ c: AgentClient, _ model: String, _ effort: String, _ mode: String) -> AgentLaunch {
            var l = AgentLaunch(client: c, folder: "/tmp")
            (l.model, l.effort, l.mode) = (model, effort, mode)
            return l
        }
        for l in [
            make(.claudeCode, "--dangerously", "", ""), make(.claudeCode, "a b", "", ""), make(.claudeCode, "", "huge", ""),
            make(.claudeCode, "", "", "bypassPermissions"),
        ] {
            #expect(throws: ToolError.self) { try l.check() }
        }
        try make(.claudeCode, "claude-opus-5-6[1m]", "max", "auto").check()
        #expect(make(.antigravity, "g", "low", "plan").arguments == ["--model", "g", "--effort", "low", "--mode", "plan"])
        #expect(make(.grokCLI, "", "", "plan").arguments == ["--permission-mode", "plan"])
        var codex = make(.codex, "m", "high", "untrusted")
        codex.resume = "id-1"
        #expect(
            codex.arguments == ["resume", "--model", "m", "-c", "model_reasoning_effort=high", "--ask-for-approval", "untrusted", "id-1"])
    }
}

@Suite struct SpeedTests {
    /// The queries that run after every new event must not read the events themselves.
    @Test func totalsComeFromIndexesAlone() throws {
        let dir = try temporary("speed")
        defer { try? FileManager.default.removeItem(at: dir) }
        let s = try Store(url: dir.appendingPathComponent("h.sqlite"))
        let plans = try s.pool.read { db in
            try [
                "SELECT session, COUNT(*) calls, SUM(status = 'error') errors, SUM(copied) copied FROM events WHERE kind = 'tool' GROUP BY session",
                "SELECT tool, COUNT(*) calls, SUM(status = 'error') errors, AVG(duration_ms) av, MAX(ts) last FROM events WHERE kind = 'tool' AND ts >= 1 AND (session = NULL OR (NULL IS NULL AND copied = 0)) GROUP BY tool",
            ]
            .map { try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN " + $0).map { $0["detail"] as String }.joined() }
        }
        #expect(plans[0].contains("COVERING INDEX events_calls") && plans[1].contains("COVERING INDEX events_tool"), "\(plans)")
    }

    @Test func aSecondSampleFindsTheSameProcesses() {
        let s = ProcessSampler()
        let a = s.sample()
        let b = s.sample()
        let names = Dictionary(a.map { ($0.pid, $0.name) }, uniquingKeysWith: { x, _ in x })
        for p in b where names[p.pid] != nil { #expect(names[p.pid] == p.name) }
    }
}
