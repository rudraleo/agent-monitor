import Foundation
import GRDB
import Testing

@testable import AgentMonitorCore

/// Samples written in each agent's published format; none of these agents is needed to run them.
@Suite struct MoreClientsTests {
    private final class Box {
        let dir = URL(fileURLWithPath: "/private/tmp/am-more-\(UUID().uuidString.prefix(8))"), store: Store
        var indexer: Indexer!
        init(_ make: (String) -> any TranscriptAdapter) throws {
            store = try Store(url: dir.appendingPathComponent("db/h.sqlite"))
            indexer = Indexer(store: store, adapters: [make(dir.path)])
        }
        deinit { try? FileManager.default.removeItem(at: dir) }
        func write(_ path: String, _ text: String, append: Bool = false) throws {
            let u = dir.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
            let old = append ? FileManager.default.contents(atPath: u.path) ?? Data() : Data()
            try (old + Data(text.utf8)).write(to: u)
        }
        func read() throws { #expect(try indexer.update().failures == [:]) }
        func events(_ session: String) throws -> [EventRow] {
            var f = Store.EventFilter()
            f.session = session
            return try store.events(f).reversed()
        }
        var sessions: [SessionRow] { get throws { try store.sessions() } }
    }
    private let long = String(repeating: "word ", count: 500)

    @Test func geminiCLI() throws {
        let b = try Box { GeminiAdapter(root: $0 + "/tmp") }
        let chat = "tmp/app/chats/session-2026-12-20T10-00-abcd1234.jsonl"
        try b.write("tmp/app/.project_root", "/w/app\n")
        try b.write(
            chat,
            #"""
            {"sessionId":"abcd1234-0000","projectHash":"h","startTime":"2026-12-20T10:00:00.000Z","kind":"main"}
            {"id":"u1","timestamp":"2026-12-20T10:00:01.000Z","type":"user","content":[{"text":"Fix the map"}]}
            {"id":"g1","timestamp":"2026-12-20T10:00:02.000Z","type":"gemini","content":"","model":"gemini-4-neon-high","toolCalls":[{"id":"c1","name":"run_shell_command","args":{"command":"ls"},"status":"executing","timestamp":"2026-12-20T10:00:02.000Z"}]}
            {"id":"g1","timestamp":"2026-12-20T10:00:02.000Z","type":"gemini","content":"Done \#(long)","model":"gemini-4-neon-high","tokens":{"input":1000,"output":10,"cached":400,"thoughts":5,"total":1015},"toolCalls":[{"id":"c1","name":"run_shell_command","args":{"command":"ls"},"status":"error","result":[{"functionResponse":{"response":{"error":"no such file"}}}],"timestamp":"2026-12-20T10:00:02.000Z"}]}
            {"$set":{"summary":"Repair the map"}}
            {"$rewindTo":"g1"}

            """#)
        try b.write(
            "tmp/app/chats/abcd1234-0000/sub1.jsonl",
            #"{"id":"g9","timestamp":"2026-12-20T10:00:03.000Z","type":"gemini","content":"sub","model":"gemini-4-neon-high","tokens":{"input":10,"output":1,"cached":0,"total":11}}"#
                + "\n")
        try b.read()
        let s = try #require(b.sessions.first)
        #expect(try b.sessions.count == 1 && s.client == .geminiCLI && s.title == "Repair the map" && s.cwd == "/w/app" && s.subagents == 1)
        #expect(
            s.toolCalls == 1 && s.toolErrors == 1 && s.tokensIn == 610 && s.tokensCached == 400 && s.tokensOut == 16
                && s.contextTokens == 1015)
        let e = try b.events(s.id)
        #expect(e.filter { $0.kind == .reply && $0.agent.isEmpty }.count == 1)
        #expect(e.first { $0.kind == .tool }?.result == "no such file")
        // All of a long reply is kept and can be searched.
        let reply = try #require(e.first { $0.kind == .reply && $0.agent.isEmpty })
        #expect(b.store.detail(reply).input.count > 2400 && b.store.detail(reply).isComplete)

        // Before 2026 a session was one JSON file.
        try b.write(
            "tmp/old/chats/session-2025-06-01T10-00-ffff0000.json",
            #"{"sessionId":"ffff0000-1","startTime":"2025-06-01T10:00:00.000Z","messages":[{"id":"u","timestamp":"2025-06-01T10:00:00.000Z","type":"user","content":"Old one"},{"id":"g","timestamp":"2025-06-01T10:00:01.000Z","type":"gemini","content":"Hi","model":"gemini-3","tokens":{"input":5,"output":2,"cached":0,"total":7}}]}"#
        )
        try b.read()
        #expect(try b.sessions.map(\.title) == ["Repair the map", "Old one"])
    }

    @Test func copilotCLI() throws {
        let b = try Box { CopilotAdapter(root: $0 + "/s") }
        func shutdown(_ id: String, _ input: Int, _ nano: Int) -> String {
            #"{"type":"session.shutdown","id":"\#(id)","timestamp":"2026-12-20T11:00:00.000Z","data":{"modelMetrics":{"gpt-5":{"usage":{"inputTokens":\#(input),"outputTokens":20,"cacheReadTokens":40,"cacheWriteTokens":0},"totalNanoAiu":\#(nano)}}}}"#
                + "\n"
        }
        try b.write(
            "s/one/events.jsonl",
            #"""
            {"type":"session.start","id":"1","timestamp":"2026-12-20T10:00:00.000Z","data":{"sessionId":"one","copilotVersion":"1.2.3","selectedModel":"gpt-5","context":{"cwd":"/w/app","branch":"main"}}}
            {"type":"user.message","id":"2","timestamp":"2026-12-20T10:00:01.000Z","data":{"content":"Add a test"}}
            {"type":"assistant.message","id":"3","timestamp":"2026-12-20T10:00:02.000Z","data":{"messageId":"m","content":"Sure"}}
            {"type":"tool.execution_start","id":"4","timestamp":"2026-12-20T10:00:03.000Z","data":{"toolCallId":"t1","toolName":"bash","arguments":{"command":"make"}}}
            {"type":"tool.execution_complete","id":"5","timestamp":"2026-12-20T10:00:05.000Z","data":{"toolCallId":"t1","success":true,"result":{"content":"ok"}}}

            """# + shutdown("6", 100, 5_000_000_000))
        try b.read()
        var s = try #require(b.sessions.first)
        #expect(
            s.cwd == "/w/app" && s.branch == "main" && s.title == "Add a test" && s.version == "1.2.3" && s.toolCalls == 1
                && s.toolErrors == 0)
        #expect(s.tokensIn == 60 && s.tokensCached == 40 && s.tokensOut == 20 && abs((s.cost ?? 0) - 0.05) < 1e-9)
        #expect(try b.events(s.id).first { $0.kind == .tool }?.durationMS == 2000)
        // Resumed: the totals include the first run.
        try b.write("s/one/events.jsonl", shutdown("7", 150, 8_000_000_000), append: true)
        try b.read()
        s = try #require(b.sessions.first)
        #expect(s.tokensIn == 110 && s.tokensOut == 20 && abs((s.cost ?? 0) - 0.08) < 1e-9)
        // With a receipt for each request, the totals are not counted as well.
        try b.write(
            "s/two/events.jsonl",
            #"{"type":"session.usage_record","id":"r1","timestamp":"2026-12-21T10:00:00.000Z","data":{"usage":{"model":"gpt-5","inputTokens":7,"outputTokens":3},"accounting":{"sourceSessionId":"two","sequence":1}}}"#
                + "\n" + shutdown("9", 7, 0))
        try b.read()
        #expect(try b.sessions.first { $0.nativeID == "two" }?.tokensIn == 7)
    }

    @Test func cline() throws {
        let b = try Box { ClineAdapter(roots: [$0 + "/c"]) }
        try b.write(
            "c/state/taskHistory.json",
            #"[{"id":"t1","ts":1,"task":"Make a page","cwdOnTaskInitialization":"/w/site","modelId":"claude-sonnet-5-6"}]"#)
        let start =
            #"[{"ts":1766200000000,"type":"say","say":"task","text":"Make a page"},{"ts":1766200001000,"type":"say","say":"api_req_started","modelInfo":{"modelId":"claude-sonnet-5-6"},"text":"{\"tokensIn\":100,\"tokensOut\":25,\"cacheReads\":10,\"cacheWrites\":20,\"cost\":0.002}"},{"ts":1766200002000,"type":"ask","ask":"command","text":"npm test"},{"ts":1766200003000,"type":"say","say":"command_output","text":"passed"},{"ts":1766200004000,"type":"say","say":"tool","text":"{\"tool\":\"editedExistingFile\",\"path\":\"a.html\"}"}"#
        try b.write("c/tasks/t1/ui_messages.json", start + "]")
        try b.write("c/sessions/s1/s1.json", #"{"session_id":"s1","cwd":"/w/cli","model":"m"}"#)
        try b.write(
            "c/sessions/s1/s1.messages.json",
            #"{"messages":[{"role":"user","ts":1766300000000,"content":"Hello"},{"role":"assistant","ts":1766300001000,"content":[{"type":"text","text":"Hi"},{"type":"tool_use","id":"x","name":"read","input":{"path":"b"}}],"modelInfo":{"id":"claude-opus-5-6"},"metrics":{"inputTokens":130,"outputTokens":5,"cacheReadTokens":20,"cacheWriteTokens":10}},{"role":"user","ts":1766300002000,"content":[{"type":"tool_result","tool_use_id":"x","content":"no","is_error":true}]}]}"#
        )
        try b.read()
        let all = try b.sessions
        let t = try #require(all.first { $0.nativeID == "t1" })
        let s = try #require(all.first { $0.nativeID == "s1" })
        #expect(
            t.cwd == "/w/site" && t.title == "Make a page" && t.tokensIn == 100 && t.tokensCached == 30 && t.cost == 0.002
                && t.toolCalls == 2)
        #expect(try b.events(t.id).first { $0.tool == "command" }?.result == "passed")
        #expect(s.cwd == "/w/cli" && s.tokensIn == 100 && s.tokensCached == 30 && s.toolErrors == 1 && s.model == "claude-opus-5-6")
        // The whole file is written again; nothing is counted twice.
        try b.write(
            "c/tasks/t1/ui_messages.json",
            start + #",{"ts":1766200005000,"type":"say","say":"completion_result","text":"\#(long) finished"}]"#)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSinceNow: 5)], ofItemAtPath: b.dir.path + "/c/tasks/t1/ui_messages.json")
        try b.read()
        let again = try #require(b.sessions.first { $0.nativeID == "t1" })
        #expect(again.tokensIn == 100 && again.toolCalls == 2)
        #expect(try b.events(again.id).filter { $0.kind == .prompt }.count == 1)
        var f = Store.EventFilter()
        f.search = "word finished"
        #expect(try b.store.events(f).count == 1)
    }

    @Test func aider() throws {
        let b = try Box { d in AiderAdapter(folders: { [d + "/p", d + "/none"] }) }
        try b.write(
            "p/.aider.chat.history.md",
            """

            # aider chat started at 2026-12-20 10:00:00

            > Aider v0.90  \n> Model: gpt-5 with diff edit format  \n
            #### add a button  \n#### and a label  \n
            Here is the change:

            # not a new chat

            > Tokens: 12k sent, 2.5k cache hit, 1.2k received. Cost: $0.03 message, $0.03 session.  \n> Applied edit to ui/app.py  \n
            # aider chat started at 2026-12-21 09:00:00

            #### hello

            Hi there

            """)
        try b.read()
        let all = try b.sessions.sorted { $0.started < $1.started }
        let s = try #require(all.first)
        #expect(all.count == 2)
        #expect(s.title.hasPrefix("add a button") && s.model == "gpt-5" && s.cwd == b.dir.path + "/p")
        #expect(s.tokensIn == 12000 && s.tokensCached == 2500 && s.tokensOut == 1200 && s.cost == 0.03 && s.toolCalls == 1)
        let e = try b.events(s.id)
        #expect(e.first { $0.kind == .prompt }?.preview == "add a button\nand a label")
        #expect(e.first { $0.kind == .reply }?.preview.contains("# not a new chat") == true)
        #expect(try b.store.pool.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM sessions") } == 2)
    }

    private func openCode(_ dir: String, second: Bool) throws -> DatabaseQueue {
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let q = try DatabaseQueue(path: dir + "/opencode.db")
        try q.writeWithoutTransaction { try $0.execute(sql: "PRAGMA journal_mode = WAL") }
        try q.write { d in
            let s = second ? "session_v2" : "session"
            try d.execute(
                sql:
                    "CREATE TABLE \(s)(id TEXT PRIMARY KEY, parent_id TEXT, directory TEXT, title TEXT, version TEXT, time_created INTEGER, time_updated INTEGER)"
            )
            try d.execute(
                sql:
                    "INSERT INTO \(s) VALUES ('ses_1', NULL, '/w/app', 'Speed up', '2.1', 1766200000000, 1766200009000), ('ses_2', 'ses_1', '/w/app', 'Look around', '2.1', 1766200001000, 1766200002000)"
            )
            if second {
                try d.execute(
                    sql: """
                        CREATE TABLE session_message(id TEXT PRIMARY KEY, session_id TEXT, type TEXT, seq INTEGER, time_created INTEGER, time_updated INTEGER, data TEXT);
                        CREATE TABLE session_part(message_id TEXT, session_id TEXT, ordinal INTEGER, type TEXT, call_id TEXT, time_created INTEGER, time_updated INTEGER, data TEXT);
                        INSERT INTO session_message VALUES
                          ('msg_1','ses_1','user',1,0,0,'{"text":"Speed it up","time":{"created":1766200000000}}'),
                          ('msg_2','ses_1','assistant',2,0,0,'{"model":{"id":"claude-opus-5-6","providerID":"anthropic"},"content":[],"cost":0.5,"tokens":{"input":100,"output":20,"reasoning":5,"cache":{"read":40,"write":10}},"time":{"created":1766200001000,"completed":1766200005000}}');
                        INSERT INTO session_part VALUES
                          ('msg_2','ses_1',0,'text',NULL,0,0,'{"type":"text","text":"Looking"}'),
                          ('msg_2','ses_1',1,'tool','c1',0,0,'{"type":"tool","id":"c1","name":"bash","state":{"status":"error","input":{"command":"make"},"error":{"message":"exit 2"}},"time":{"created":1766200002000,"completed":1766200004000}}');
                        """)
            } else {
                try d.execute(
                    sql: """
                        CREATE TABLE message(id TEXT PRIMARY KEY, session_id TEXT, time_created INTEGER, time_updated INTEGER, data TEXT);
                        CREATE TABLE part(id TEXT PRIMARY KEY, message_id TEXT, session_id TEXT, time_created INTEGER, time_updated INTEGER, data TEXT);
                        INSERT INTO message VALUES
                          ('msg_1','ses_1',1,0,'{"role":"user","time":{"created":1766200000000}}'),
                          ('msg_2','ses_1',2,0,'{"role":"assistant","modelID":"claude-opus-5-6","cost":0.5,"tokens":{"input":100,"output":20,"reasoning":5,"cache":{"read":40,"write":10}},"time":{"created":1766200001000,"completed":1766200005000}}');
                        INSERT INTO part VALUES
                          ('p1','msg_1','ses_1',1,0,'{"type":"text","text":"Speed it up"}'),
                          ('p2','msg_2','ses_1',2,0,'{"type":"text","text":"Looking"}'),
                          ('p3','msg_2','ses_1',3,0,'{"type":"tool","callID":"c1","tool":"bash","state":{"status":"error","input":{"command":"make"},"error":"exit 2","time":{"start":1766200002000,"end":1766200004000}}}');
                        """)
            }
        }
        return q
    }

    @Test(arguments: [true, false]) func openCodeInBothDesigns(_ second: Bool) throws {
        let b = try Box { OpenCodeAdapter(root: $0 + "/oc") }
        var q: DatabaseQueue? = try openCode(b.dir.path + "/oc", second: second)
        try b.read()
        let s = try #require(b.sessions.first)
        #expect(s.id == "openCode:ses_1" && s.title == "Speed up" && s.cwd == "/w/app" && s.subagents == 1)
        #expect(s.tokensIn == 100 && s.tokensCached == 50 && s.tokensOut == 25 && s.cost == 0.5 && s.toolCalls == 1 && s.toolErrors == 1)
        let e = try b.events(s.id)
        #expect(e.first { $0.kind == .prompt }?.preview == "Speed it up")
        #expect(e.first { $0.kind == .tool }.map { "\($0.title) \($0.result) \($0.durationMS ?? 0)" } == "make exit 2 2000")
        // A session that goes on is read again, and only once.
        let t = second ? "session_v2" : "session"
        try q!.write { try $0.execute(sql: "UPDATE \(t) SET title = 'Much faster', time_updated = time_updated + 5000 WHERE id = 'ses_1'") }
        try b.read()
        #expect(try b.sessions.map(\.title) == ["Much faster"] && b.sessions[0].tokensIn == 100)
        // Closed, the database has no side files left.
        try q!.close()
        q = nil
        let other = try Store(url: b.dir.appendingPathComponent("db2/h.sqlite"))
        #expect(try Indexer(store: other, adapters: [OpenCodeAdapter(root: b.dir.path + "/oc")]).update().failures == [:])
        #expect(try other.sessions().count == 1)
    }

    /// OpenCode's fork copies messages under new ids, with their times, tokens and cost.
    @Test func anOpenCodeForkIsCountedOnce() throws {
        let b = try Box { OpenCodeAdapter(root: $0 + "/oc") }
        let q = try openCode(b.dir.path + "/oc", second: false)
        try b.read()
        try q.write {
            try $0.execute(
                sql: """
                    INSERT INTO session VALUES ('ses_9', NULL, '/w/app', 'Fork', '2.1', 1766200010000, 1766200010000);
                    INSERT INTO message SELECT 'fork_' || id, 'ses_9', time_created, 0, data FROM message WHERE session_id = 'ses_1';
                    INSERT INTO part SELECT 'fork_' || id, 'fork_' || message_id, 'ses_9', time_created, 0, data FROM part WHERE session_id = 'ses_1';
                    """)
        }
        b.indexer.lookAgain()
        try b.read()
        #expect(try b.sessions.count == 2)
        #expect(try b.store.totals(since: .distantPast).cost == 0.5 && b.store.totals(since: .distantPast).toolCalls == 1)
        // The original goes on and is read again; its call is still its own.
        try q.write { try $0.execute(sql: "UPDATE session SET time_updated = time_updated + 60000 WHERE id = 'ses_1'") }
        try b.read()
        #expect(try b.store.totals(since: .distantPast).cost == 0.5 && b.store.totals(since: .distantPast).toolCalls == 1)
        #expect(try b.sessions.first { $0.nativeID == "ses_1" }?.copiedCalls == 0)
    }

    @Test func savedCopiesOutliveARereadThatCannotSave() throws {
        let b = try Box { ClineAdapter(roots: [$0 + "/c"]) }
        func chat(_ more: String) -> String { #"[{"ts":1766200000000,"type":"say","say":"text","text":"\#(long) end"}\#(more)]"# }
        try b.write("c/tasks/1/ui_messages.json", chat(""))
        try b.read()
        let e = try #require(b.events(b.sessions[0].id).first)
        #expect(b.store.detail(e).input.hasSuffix(" end"))
        b.store.setSavesFullText(false)
        try b.write("c/tasks/1/ui_messages.json", chat(#",{"ts":1766200001000,"type":"say","say":"text","text":"\#(long) later"}"#))
        try b.read()
        let now = try b.events(b.sessions[0].id)
        #expect(now.map { b.store.detail($0).input.hasSuffix(" end") }.filter { $0 }.count == 1)
        // Nothing new is saved while saving is off.
        #expect(now.allSatisfy { !b.store.detail($0).input.hasSuffix(" later") })
    }

    @Test func aLateResultKeepsTheArgumentsAndHidesSecrets() throws {
        let b = try Box { CopilotAdapter(root: $0 + "/s") }
        let key = "AKIA" + "ABCDEFGH12345678"
        try b.write(
            "s/one/events.jsonl",
            #"{"type":"tool.execution_start","id":"4","timestamp":"2026-12-20T10:00:03.000Z","data":{"toolCallId":"t1","toolName":"bash","arguments":{"command":"echo \#(long) \#(key)"}}}"#
                + "\n")
        try b.read()
        try b.write(
            "s/one/events.jsonl",
            #"{"type":"tool.execution_complete","id":"5","timestamp":"2026-12-20T10:00:05.000Z","data":{"toolCallId":"t1","success":true,"result":{"content":"\#(long) \#(key) out"}}}"#
                + "\n", append: true)
        try b.read()
        let e = try #require(b.events(b.sessions[0].id).first)
        let d = b.store.detail(e)
        #expect(d.input.contains("echo word") && d.output.hasSuffix("••• out") && d.isComplete)
        #expect(!d.input.contains(key) && !d.output.contains(key))
    }

    @Test func loopsAreFound() throws {
        let b = try Box { CopilotAdapter(root: $0 + "/s") }
        var text = ""
        var n = 0
        func call(_ tool: String, _ args: String, ok: Bool) {
            n += 1
            text +=
                #"{"type":"tool.execution_start","id":"a\#(n)","timestamp":"2026-12-20T10:00:03.000Z","data":{"toolCallId":"t\#(n)","toolName":"\#(tool)","arguments":\#(args)}}"#
                + "\n"
            text +=
                #"{"type":"tool.execution_complete","id":"b\#(n)","timestamp":"2026-12-20T10:00:04.000Z","data":{"toolCallId":"t\#(n)","success":\#(ok),"result":{"content":""}}}"#
                + "\n"
        }
        for _ in 0..<3 { call("bash", #"{"command":"make"}"#, ok: false) }
        call("bash", #"{"command":"make all"}"#, ok: false)
        try b.write("s/one/events.jsonl", text)
        text = ""
        for i in 0..<10 {
            call("edit", #"{"path":"/w/a.c"}"#, ok: true)
            if i % 2 == 0 { call("bash", #"{"command":"t \#(i)"}"#, ok: false) }
        }
        try b.write("s/two/events.jsonl", text)
        try b.read()
        #expect(
            try b.store.loops(since: .distantPast) == [
                "copilotCLI:one": LoopSign(count: 3, what: "make"), "copilotCLI:two": LoopSign(count: 5, what: "/w/a.c", isEdit: true),
            ])
        #expect(try b.store.loops(since: .now).isEmpty)
    }

    @Test func scriptsAreRecognised() {
        #expect(ProcessSampler.client(script: "/opt/homebrew/bin/gemini") == .geminiCLI)
        #expect(ProcessSampler.client(script: "/x/node_modules/@github/copilot/index.js") == .copilotCLI)
        // As IntelliJ runs it.
        #expect(ProcessSampler.client(path: "/c/node_modules/@xai-official/grok/bin/grok-native", comm: "grok-native") == .grokCLI)
        #expect(ProcessSampler.client(script: "/w/gemini/server.js") == nil && ProcessSampler.client(script: "") == nil)
    }

    @Test func nothingIsKeptWhenCopiesAreOff() throws {
        let b = try Box { ClineAdapter(roots: [$0 + "/c"]) }
        b.store.setSavesFullText(false)
        try b.write(
            "c/tasks/t/ui_messages.json",
            #"[{"ts":1766200000000,"type":"say","say":"task","text":"\#(long) secretword"},{"ts":1766200002000,"type":"ask","ask":"command","text":"ls"}]"#
        )
        try b.read()
        var f = Store.EventFilter()
        f.search = "secretword"
        #expect(try b.store.events(f).isEmpty && b.sessions.count == 1)
    }
}
