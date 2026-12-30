import Foundation
import GRDB
import Testing

@testable import AgentMonitorCore

/// What a review of the numbers found.
@Suite struct ReviewTests {
    private func folder() throws -> URL {
        let u = URL(fileURLWithPath: "/private/tmp/am-review-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }
    private func write(_ text: String, _ u: URL) throws {
        try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: u)
    }
    private func reply(_ id: String, cwd: String, second: Int = 1) -> String {
        #"{"type":"assistant","timestamp":"2026-12-25T10:00:0\#(second).000Z","cwd":"\#(cwd)","message":{"id":"\#(id)","model":"claude-opus-5-6","content":[{"type":"text","text":"hi"}],"usage":{"input_tokens":1000000,"output_tokens":0}}}"#
            + "\n"
    }

    @Test func claudesOwnRequestsCount() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        try write(reply("m1", cwd: "/w/app"), dir.appendingPathComponent("p/-w-app/s1.jsonl"))
        func row(_ source: String, _ rest: String) -> String {
            #"{"type":"attachment","timestamp":"2026-12-25T10:00:05.000Z","cwd":"/w/app","attachment":{"type":"model_call","source":"\#(source)",\#(rest)}}"#
                + "\n"
        }
        // A page is fetched with another model while the conversation is being compacted.
        try write(
            row("compact", #""sent":{"model":"claude-opus-5-6"}"#)
                + #"{"type":"user","timestamp":"2026-12-25T10:00:05.000Z","message":{"role":"user","content":"Sum up"}}"# + "\n"
                + row("WebFetch", #""sent":{"model":"claude-haiku-5-5"}"#) + row("WebFetch", #""came":{"requestId":"r0"}"#)
                + row("compact", #""came":{"requestId":"r1","usage":{"input_tokens":0,"output_tokens":100000}}"#),
            dir.appendingPathComponent("p/-w-app/s1/subagents/model-calls/calls.jsonl.record"))
        let store = try Store(url: dir.appendingPathComponent("db/h.sqlite"))
        try Indexer(store: store, adapters: [ClaudeAdapter(root: dir.path + "/p")]).update()
        let s = try #require(store.sessions().first)
        // 1M in at $4, and 100k out at $20 a million.
        #expect(s.cost == 6 && s.tokensOut == 100_000 && s.subagents == 0 && s.contextTokens == 1_000_000)
        #expect(try store.events(.init()).allSatisfy { $0.kind != .prompt })
    }

    @Test func aSessionStaysWithTheProjectItBeganIn() throws {
        #expect(ClaudeAdapter.project("/w/my.app/web/src", file: "/x/projects/-w-my-app/s.jsonl") == "/w/my.app")
        #expect(ClaudeAdapter.project("/elsewhere", file: "/x/projects/-w-my-app/s.jsonl") == nil)
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        // The first line already names a folder further in.
        try write(reply("m1", cwd: "/w/app/web") + reply("m2", cwd: "/tmp/x", second: 2), dir.appendingPathComponent("p/-w-app/s1.jsonl"))
        let store = try Store(url: dir.appendingPathComponent("db/h.sqlite"))
        try Indexer(store: store, adapters: [ClaudeAdapter(root: dir.path + "/p")]).update()
        #expect(try store.sessions().map(\.cwd) == ["/w/app"])
        var b = Budget()
        b.project = "/w/app"
        #expect(try store.state(b, planSince: nil, now: Date(timeIntervalSince1970: Parse.date("2026-12-25T12:00:00.000Z")!)).spent == 8)
    }

    @Test func anOriginalThatIsReadAgainKeepsItsCalls() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let call =
            #"{"type":"assistant","timestamp":"2026-12-25T10:00:01.000Z","cwd":"/w/app","message":{"id":"m1","model":"claude-opus-5-6","content":[{"type":"tool_use","id":"toolu_0123456789abcdef","name":"Bash","input":{"command":"ls"}}],"usage":{"input_tokens":1,"output_tokens":1}}}"#
            + "\n"
        let one = dir.appendingPathComponent("p/-w-app/s1.jsonl")
        try write(call + reply("m2", cwd: "/w/app"), one)
        Thread.sleep(forTimeInterval: 0.02)
        try write(call, dir.appendingPathComponent("p/-w-app/s2.jsonl"))
        let store = try Store(url: dir.appendingPathComponent("db/h.sqlite"))
        let i = Indexer(store: store, adapters: [ClaudeAdapter(root: dir.path + "/p")])
        try i.update()
        #expect(try store.totals(since: .distantPast).toolCalls == 1)
        try write(call, one)
        try i.update()
        #expect(try store.totals(since: .distantPast).toolCalls == 1)
    }

    @Test func aScriptIsSeenAsItsAgent() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let script = dir.appendingPathComponent("gemini")
        try write("import time\ntime.sleep(30)\n", script)
        let python = try #require(
            ["/Applications/Xcode.app/Contents/Developer/usr/bin/python3", "/Library/Developer/CommandLineTools/usr/bin/python3"].first(
                where: FileManager.default.isExecutableFile))
        let p = Process()
        (p.executableURL, p.arguments) = (URL(fileURLWithPath: python), [script.path])
        try p.run()
        defer { p.terminate() }
        let sampler = ProcessSampler()
        var found: AgentProcess?
        for _ in 0..<40 where found == nil {
            usleep(100_000)
            found = sampler.sample().first { $0.pid == p.processIdentifier }
        }
        #expect(found?.client == .geminiCLI)
    }

    @Test func stoppingReachesAgentsStartedByTheAgent() {
        func process(_ pid: Int32, _ parent: Int32, root: Int32) -> AgentProcess {
            AgentProcess(
                pid: pid, ppid: parent, root: root, name: "", role: "", client: .claudeCode, cwd: "", started: .now, cpu: 0, memory: 0,
                watts: 0, threads: 1)
        }
        let all = [
            process(10, 1, root: 10), process(11, 10, root: 10), process(12, 11, root: 12), process(13, 12, root: 12),
            process(20, 1, root: 20),
        ]
        #expect(ProcessStop.group(10, in: all).map(\.pid) == [10, 11, 12, 13] && ProcessStop.group(12, in: all).map(\.pid) == [12, 13])
    }

    @Test func alertsToldOnceStayToldAfterADay() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try Store(url: dir.appendingPathComponent("h.sqlite"))
        let old = Date().addingTimeInterval(-25 * 3600)
        try store.record([AlertKind.budget, .cpu].map { FiredAlert(ts: old, kind: $0, key: "k", session: nil, title: "", body: "") })
        #expect(try Array(store.lastFired().keys) == ["budget:k"])
    }

    @Test func numbersFromUsage() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("h.sqlite")
        let store = try Store(url: url)
        let now = Date()
        let calendar = Calendar.current
        func add(
            _ client: AgentClient, _ id: String, _ ts: Date, model: String = "claude-opus-5-6", write1h: Int = 0, input: Int = 0,
            cost: Double?
        ) throws {
            try store.pool.write { db in
                try Writer(db: db, file: SourceFile(client: client, path: "/x/\(id)", nativeID: id)).usage(
                    id: id, ts: ts.timeIntervalSince1970, model: model, input: input, write: write1h, write1h: write1h, read: 0, output: 0,
                    thinking: 0, cost: cost)
            }
        }
        // Half an hour into a day in summer and one in winter, whatever the clocks did in between.
        let days = [DateComponents(year: 2026, month: 7, day: 15, minute: 30), DateComponents(year: 2026, month: 11, day: 20, minute: 30)]
            .map { calendar.date(from: $0)! }
        for (i, d) in days.enumerated() { try add(.claudeCode, "d\(i)", d, cost: 1) }
        #expect(try store.usageSeries(since: .distantPast, bucket: 86400, metric: .cost).map(\.ts) == days.map(calendar.startOfDay))
        // An agent first used today isn't spread over the week others were used in.
        try add(.codex, "c", now.addingTimeInterval(-60), cost: 70)
        var b = Budget()
        (b.client, b.period, b.countsPlan) = (.codex, .month, false)
        let s = try store.state(b, planSince: .distantPast, now: now)
        let left = s.period.end.timeIntervalSince(now) / 86400
        #expect(s.spent == 70 && abs(s.projected - (70 + 70 * left)) < 0.01)
        // A price that comes later still tells one-hour cache writes and long prompts apart.
        try add(.claudeCode, "w", now, write1h: 1_000_000, cost: nil)
        try add(.claudeCode, "h", now, model: "claude-haiku-5-5", input: 1_000_000, cost: nil)
        let again = try Store(url: url)
        let cost = try again.pool.read { d in
            try ["w", "h"].map { try Double.fetchOne(d, sql: "SELECT cost FROM usage WHERE msg_id = ?", arguments: [$0]) }
        }
        #expect(cost == [8, 0.5])
    }

    @Test func aLongKeyAtTheStartStillLeavesAShortenedText() {
        let key = "-----BEGIN RSA PRIVATE KEY-----\n" + String(repeating: "A1b2C3d4", count: 600) + "\n-----END RSA PRIVATE KEY-----\n"
        let s = Writer.safe(key + String(repeating: "log line ", count: 1600))
        #expect(Writer.isClipped(s) && s.contains("log line") && !s.contains("A1b2C3d4"))
    }

    @Test func theStatusLineGetsWholeLinesAndComesBack() throws {
        let p = Process()
        let out = Pipe()
        let into = Pipe()
        (p.executableURL, p.arguments) = (
            URL(fileURLWithPath: "/bin/sh"), ["-c", HookSetup.statusLine(wrapping: "set -e; read -r x; echo got $x")]
        )
        (p.standardOutput, p.standardInput) = (out, into)
        try p.run()
        into.fileHandleForWriting.write(Data("hello\n".utf8))
        try into.fileHandleForWriting.close()
        #expect(String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self) == "got hello\n")
        let ours = HookSetup.statusLine(wrapping: "")
        #expect(HookSetup.original(ours) == "" && HookSetup.original(HookSetup.statusLine(wrapping: "a b")) == "a b")
        // Edited by hand afterwards, it is given back and not deleted.
        #expect(HookSetup.original(String(ours.dropLast(4)) + "~/mine.sh") == "~/mine.sh")
        #expect(HookSetup.original(HookSetup.statusLine(wrapping: "a b") + "; date")?.hasSuffix("; date") == true)
    }

    @Test func namesAndSecretsStayIn() throws {
        func title(_ t: String, _ names: Bool) -> String {
            WebhookMessage(FiredAlert(ts: .now, kind: .budget, key: "k", session: nil, title: t, body: ""), includesNames: names).title
        }
        #expect(title("Monthly budget for Codex in secret-client is used up", false) == "Monthly budget for a project is used up")
        #expect(title("Monthly budget for secret-client may run out", true).contains("secret-client"))
        #expect(title("Weekly budget for Codex is used up", false) == "Weekly budget for Codex is used up")
        let key = "AKIA" + "ABCDEFGH12345678"
        #expect(!AttentionRequest(session: "s", type: "permission_prompt", message: "run \(key)", at: .now).message.contains(key))
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let text = String(repeating: "word ", count: 500) + key + " deploy_target=staging " + String(repeating: "more ", count: 500)
        try write(
            #"{"type":"user","timestamp":"2026-12-25T10:00:00.000Z","cwd":"/w/app","message":{"role":"user","content":"\#(text)"}}"# + "\n"
                + reply("m1", cwd: "/w/app"), dir.appendingPathComponent("p/-w-app/s1.jsonl"))
        let store = try Store(url: dir.appendingPathComponent("db/h.sqlite"))
        try Indexer(store: store, adapters: [ClaudeAdapter(root: dir.path + "/p")]).update()
        try store.saveFullText()
        var f = Store.EventFilter()
        f.search = "deploy_target"
        let x = try #require(store.events(f).first?.excerpt)
        #expect(x.contains("deploy_target=staging") && !x.contains(key))
    }

    @Test func foldersWithOneNameAreToldApart() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try Store(url: dir.appendingPathComponent("h.sqlite"))
        try store.pool.write { db in
            for c in ["/a/app", "/b/app", "/c/web"] {
                let w = try Writer(db: db, file: SourceFile(client: .codex, path: c, nativeID: c))
                var s = FileState()
                (s.cwd, s.branch, s.model) = (c, "main", "m")
                s.touch(1000)
                try w.save(s)
                try w.usage(id: c, ts: 1000, model: "m", input: 1, write: 0, read: 0, output: 1, thinking: 0, cost: 1)
            }
        }
        #expect(try Set(store.usage(since: .distantPast, by: .branch).map(\.name)) == ["/a/app: main", "/b/app: main", "web: main"])
    }

    @Test func aFinishedAiderChatIsNotReadAgain() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let u = dir.appendingPathComponent(".aider.chat.history.md")
        let chat = "# aider chat started at 2026-12-20 10:00:00\n\n#### hi\n\nhello\n"
        try write(chat + chat, u)
        let a = AiderAdapter(folders: { [dir.path] })
        func mine() -> [SourceFile] { a.discover().filter { $0.path.hasPrefix(dir.path) } }
        let one = mine().map { a.revision($0) }
        Thread.sleep(forTimeInterval: 0.02)
        try write(chat + chat + "more\n", u)
        let two = mine().map { a.revision($0) }
        #expect(one.count == 2 && two[0] == one[0] && two[1] != one[1])
    }

    @Test func theAppOfALooseHelperIsFound() throws {
        #expect(
            ProcessPlace.isHelper("herdr-core", of: "Herdr") && !ProcessPlace.isHelper("claude", of: "Claude")
                && !ProcessPlace.isHelper("-zsh", of: ""))
        // macOS keeps the environment of its own programs to itself, so not one of those.
        let python = try #require(
            ["/Applications/Xcode.app/Contents/Developer/usr/bin/python3", "/Library/Developer/CommandLineTools/usr/bin/python3"].first(
                where: FileManager.default.isExecutableFile))
        let p = Process()
        (p.executableURL, p.arguments) = (URL(fileURLWithPath: python), ["-c", "import time; time.sleep(30)"])
        p.environment = ["__CFBundleIdentifier": "com.example.editor"]
        try p.run()
        defer { p.terminate() }
        var found: String?
        for _ in 0..<40 where found == nil {
            usleep(50_000)
            found = ProcessSampler.environment(p.processIdentifier, "__CFBundleIdentifier")
        }
        #expect(found == "com.example.editor")
    }
}
