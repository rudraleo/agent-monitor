import Foundation
import Testing

@testable import AgentMonitorCore

@Suite struct HookEventTests {
    private func event(_ json: String, from: String = "") -> HookEvent? { HookEvent(Data(((from.isEmpty ? "" : from + "\n") + json).utf8)) }
    private func session(_ e: HookEvent?) -> String? {
        switch e {
        case .attention(let r): "asks " + r.session
        case .turn(let t): (t.isWorking ? "works " : "idle ") + t.session
        case .limits: "limits"
        case nil: nil
        }
    }

    @Test func onlyRequestsForTheUserRaiseAttention() {
        func claude(_ type: String, _ event: String = "Notification") -> String? {
            session(self.event(#"{"hook_event_name":"\#(event)","notification_type":"\#(type)","session_id":"s1","message":"m"}"#))
        }
        #expect(claude("permission_prompt") == "asks claudeCode:s1")
        #expect(claude("idle_prompt") == nil && claude("permission_prompt", "Stop") == nil && claude("", "UserPromptSubmit") == nil)
        #expect(event("junk") == nil && event("") == nil && event("{}", from: "codex") == nil)
        #expect(event(#"{"hook_event_name":"Stop","session_id":"s"}"#, from: "nobody") == nil)
        #expect(event(#"{"hook_event_name":"Notification","notification_type":"permission_prompt"}"#) == nil)
    }

    @Test func grokIsRecognisedEvenThroughClaudesHook() {
        let ask =
            #"{"hookEventName":"notification","hook_event_name":"Notification","sessionId":"g1","notificationType":"permission_prompt","notification_type":"permission_prompt","message":"Run ls?"}"#
        #expect(session(event(ask)) == "asks grokCLI:g1")
        #expect(session(event(ask, from: "grokCLI")) == "asks grokCLI:g1")
        #expect(
            session(
                event(
                    #"{"hookEventName":"notification","hook_event_name":"Notification","session_id":"g1","notification_type":"idle_prompt"}"#,
                    from: "grokCLI")) == "idle grokCLI:g1")
        let prompt = #"{"hookEventName":"user_prompt_submit","hook_event_name":"UserPromptSubmit","session_id":"g1"}"#
        #expect(session(event(prompt, from: "grokCLI")) == "works grokCLI:g1")
        #expect(event(prompt.replacingOccurrences(of: "}", with: #","agent_type":"explore"}"#), from: "grokCLI") == nil)
    }

    @Test func codexAsksWithItsReasonOrTheToolsName() {
        guard
            case .attention(let a) = event(
                #"{"hook_event_name":"PermissionRequest","session_id":"c1","tool_name":"Bash","tool_input":{"command":"rm x","description":"Delete x"}}"#,
                from: "codex"),
            case .attention(let b) = event(
                #"{"hook_event_name":"PermissionRequest","session_id":"c1","tool_name":"mcp__fs__read","tool_input":{}}"#, from: "codex")
        else {
            Issue.record("not a request")
            return
        }
        #expect(a.session == "codex:c1" && a.message == "Delete x" && b.message == "Codex asks to use read")
        #expect(session(event(#"{"hook_event_name":"Interrupt","session_id":"c1"}"#, from: "codex")) == "idle codex:c1")
        // Claude Code's own event of that name can still be answered by another hook.
        #expect(event(#"{"hook_event_name":"PermissionRequest","session_id":"c1","tool_name":"Bash"}"#) == nil)
    }

    @Test func theSameRequestTwiceIsNoticed() {
        let t = Date()
        let a = AttentionRequest(session: "s", type: "permission_prompt", message: "m", at: t)
        #expect(a.repeats(AttentionRequest(session: "s", type: "permission_prompt", message: "m", at: t - 1)))
        #expect(!a.repeats(AttentionRequest(session: "s", type: "permission_prompt", message: "m", at: t - 10)))
        #expect(!a.repeats(AttentionRequest(session: "s", type: "permission_prompt", message: "n", at: t)) && !a.repeats(nil))
    }

    /// Runs the very command that is written into each agent's settings.
    @Test(.timeLimit(.minutes(1)), arguments: HookSetup.clients) func theInstalledCommandReachesTheListener(_ c: AgentClient) async throws {
        let home = URL(fileURLWithPath: "/tmp/am-\(UUID().uuidString.prefix(8))")
        let dir = home.appendingPathComponent("Library/Application Support/AgentMonitor")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let (events, sink) = AsyncStream.makeStream(of: HookEvent.self)
        let l = try HookListener(path: dir.path + "/hooks.sock") { sink.yield($0) }
        defer { l.stop() }
        let name = c == .codex ? "PermissionRequest" : "Notification"
        var it = events.makeAsyncIterator()
        var quickest = Double.infinity
        // Grok waits for its hooks. One try can be slow because of all the other tests, but not every one.
        for _ in 0..<10 where quickest >= 1.5 {
            let started = Date()
            let r = try Program.run(
                "/bin/sh", ["-c", HookSetup.command(c)], home: home.path,
                stdin: Data(
                    #"{"hook_event_name":"\#(name)","notification_type":"permission_prompt","session_id":"x","tool_name":"Bash"}"#.utf8),
                extra: ["HOME": home.path], timeout: 10)
            #expect(r.status == 0 && r.out.isEmpty && r.err.isEmpty)
            quickest = min(quickest, Date().timeIntervalSince(started))
            #expect(session(await it.next()) == "asks \(c.rawValue):x")
        }
        #expect(quickest < 1.5)
    }

    /// On macOS 26, nc doesn't say when it has sent everything, and the agent waits until it is let go.
    @Test(.timeLimit(.minutes(1))) func aSenderThatStaysOnTheLineIsLetGoAtOnce() async throws {
        let path = "/tmp/am-\(UUID().uuidString.prefix(8)).sock"
        let (events, sink) = AsyncStream.makeStream(of: HookEvent.self)
        let l = try HookListener(path: path) { sink.yield($0) }
        defer { l.stop() }
        var it = events.makeAsyncIterator()
        var quickest = Double.infinity
        for _ in 0..<10 where quickest >= 1.5 {
            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            defer { close(fd) }
            var address = sockaddr_un()
            address.sun_family = sa_family_t(AF_UNIX)
            withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: Array(path.utf8)) }
            let connected = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
            }
            try #require(connected == 0)
            // In two parts, the first of which ends like a whole message.
            let started = Date()
            for part in [
                #"{"hook_event_name":"Notification","notification_type":"permission_prompt","tool_input":{"a":1}"#,
                #","session_id":"x"}"# + "\n",
            ] {
                _ = part.withCString { write(fd, $0, strlen($0)) }
                usleep(50_000)
            }
            var byte: UInt8 = 0
            #expect(read(fd, &byte, 1) <= 0)
            quickest = min(quickest, Date().timeIntervalSince(started))
            #expect(session(await it.next()) == "asks claudeCode:x")
        }
        #expect(quickest < 1.5)
    }

    @Test(.timeLimit(.minutes(1))) func aMessageReadLateIsNotLost() async throws {
        let home = URL(fileURLWithPath: "/tmp/am-\(UUID().uuidString.prefix(8))")
        let dir = home.appendingPathComponent("Library/Application Support/AgentMonitor")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let (events, sink) = AsyncStream.makeStream(of: HookEvent.self)
        let readers = DispatchQueue(label: "late")
        let l = try HookListener(path: dir.path + "/hooks.sock", readers: readers) { sink.yield($0) }
        defer { l.stop() }
        // No thread is free for longer than the sender waits.
        readers.suspend()
        _ = try Program.run(
            "/bin/sh", ["-c", HookSetup.command(.claudeCode)], home: home.path,
            stdin: Data(#"{"hook_event_name":"Notification","notification_type":"permission_prompt","session_id":"x"}"#.utf8))
        try await Task.sleep(for: .seconds(0.5))
        readers.resume()
        var it = events.makeAsyncIterator()
        #expect(session(await it.next()) == "asks claudeCode:x")
    }
}

@Suite struct HookSetupTests {
    private let home = FileManager.default.temporaryDirectory.appendingPathComponent("agentmon-setup-\(UUID())").path
    private func write(_ s: String, _ path: String) throws {
        let u = URL(fileURLWithPath: home + path)
        try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(s.utf8).write(to: u)
    }
    private func read(_ path: String) -> String { (try? String(contentsOfFile: home + path, encoding: .utf8)) ?? "" }

    @Test(arguments: HookSetup.clients) func turnsOnAndOffWithoutTouchingOtherHooks(_ c: AgentClient) throws {
        defer { try? FileManager.default.removeItem(atPath: home) }
        let setup = HookSetup(home: home)
        let path = String(setup.file(c)!.dropFirst(home.count))
        let event = HookSetup.events(c)[0].name
        let before =
            #"{"zeta":1,"hooks":{"\#(event)":[{"hooks":[{"type":"command","command":"say hi"}]}],"Other":[{"hooks":[]}]},"alpha":2}"#
        try write(before, path)
        #expect(!setup.isOn(c))
        try setup.set(c, on: true)
        let once = read(path)
        #expect(setup.isOn(c) && once.contains("say hi") && once.contains(HookSetup.mark))
        // The order of the person's own settings stays.
        #expect(once.range(of: "zeta")!.lowerBound < once.range(of: "alpha")!.lowerBound)
        try setup.set(c, on: true)
        #expect(read(path) == once)
        try setup.set(c, on: false)
        #expect(!setup.isOn(c))
        #expect(
            NSDictionary(dictionary: PluginContents.object(Data(read(path).utf8))!).isEqual(to: PluginContents.object(Data(before.utf8))!))
    }

    @Test func startsAFileAndLeavesABrokenOneAlone() throws {
        defer { try? FileManager.default.removeItem(atPath: home) }
        let setup = HookSetup(home: home)
        try setup.set(.grokCLI, on: true)
        #expect(setup.isOn(.grokCLI) && setup.isPresent(.grokCLI) && !setup.isPresent(.codex))
        for bad in ["{ not json", #"{"hooks":[]}"#, #"{"hooks":{"Stop":{}}}"#] {
            try write(bad, "/.codex/hooks.json")
            #expect(throws: ToolError.self) { try setup.set(.codex, on: true) }
            #expect(read("/.codex/hooks.json") == bad)
        }
    }

    @Test func anEntryFromTheOldScriptCountsAsOn() throws {
        defer { try? FileManager.default.removeItem(atPath: home) }
        try write(
            #"{"hooks":{"Notification":[{"matcher":"permission_prompt","hooks":[{"type":"command","command":"/usr/bin/nc -U \"$HOME/Library/Application Support/AgentMonitor/hooks.sock\"","async":true}]}]}}"#,
            "/.claude/settings.json")
        let setup = HookSetup(home: home)
        #expect(setup.isOn(.claudeCode))
        try setup.set(.claudeCode, on: true)
        #expect(read("/.claude/settings.json").components(separatedBy: HookSetup.mark).count == 2)
    }
}

@Suite struct ReportedTurnTests {
    private func status(_ t: TurnReport?, lastWrite: Double, now: Date) -> (SessionStatus, Bool) {
        let s = SessionRow(
            id: "codex:a", client: .codex, nativeID: "a", title: "T", cwd: "/w", model: "", branch: "", version: "", entrypoint: "",
            permissionMode: "", effort: "",
            started: now - 9000, last: now - lastWrite, lastActivity: now - lastWrite, contextTokens: 0, contextWindow: 0, compactions: 0)
        let p = AgentProcess(
            pid: 9, ppid: 1, root: 9, name: "codex", role: "Agent", client: .codex, cwd: "/w", started: now - 9500, cpu: 0, memory: 0,
            watts: 0, threads: 1)
        let r = Live.join(sessions: [s], processes: [p], registry: [], turns: t.map { ["codex:a": $0] } ?? [:], now: now).sessions[0]
        return (r.status, r.statusIsEstimated)
    }

    @Test func aReportReplacesTheGuess() {
        let now = Date()
        func turn(_ working: Bool, _ ago: Double) -> TurnReport { TurnReport(session: "codex:a", isWorking: working, at: now - ago) }
        #expect(status(nil, lastWrite: 60, now: now) == (.idle, true))
        // A long quiet command is still work, and a turn that just ended is not.
        #expect(status(turn(true, 90), lastWrite: 60, now: now) == (.working, false))
        #expect(status(turn(false, 1), lastWrite: 2, now: now) == (.idle, false))
        // Reports that must have been missed: later activity, or half an hour of silence.
        #expect(status(turn(false, 300), lastWrite: 5, now: now) == (.working, true))
        #expect(status(turn(true, 4000), lastWrite: 3000, now: now) == (.idle, true))
    }

    @Test func aProcessKnowsWhatStartedIt() {
        #expect(ProcessPlace.ancestors(getpid()).first == getppid())
        #expect(ProcessPlace.ancestors(-5).isEmpty && ProcessPlace.terminal(-5) == nil)
    }
}

@Suite struct FullTextSearchTests {
    private final class Box {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("agentmon-find-\(UUID())")
        let store: Store, indexer: Indexer
        init() throws {
            try FileManager.default.createDirectory(atPath: dir.path + "/projects/p", withIntermediateDirectories: true)
            store = try Store(url: dir.appendingPathComponent("db/h.sqlite"))
            indexer = Indexer(store: store, adapters: [ClaudeAdapter(root: dir.path + "/projects")])
        }
        deinit { try? FileManager.default.removeItem(at: dir) }
        func say(_ text: String, id: String, file: String = "s1") throws {
            let row =
                #"{"type":"assistant","timestamp":"2026-12-25T10:00:0\#(id).000Z","cwd":"/w","message":{"id":"m\#(id)","model":"claude-opus-5-6","content":[{"type":"text","text":"\#(text)"}],"usage":{"input_tokens":1,"output_tokens":1}}}"#
                + "\n"
            let path = dir.path + "/projects/p/\(file).jsonl"
            let old = FileManager.default.contents(atPath: path) ?? Data()
            try (old + Data(row.utf8)).write(to: URL(fileURLWithPath: path))
            try indexer.update()
        }
        func find(_ s: String, session: String? = nil) throws -> [EventRow] {
            var f = Store.EventFilter()
            (f.search, f.session) = (s, session)
            return try store.events(f)
        }
    }
    private let long = String(repeating: "filler ", count: 600)

    @Test func findsWhatThePreviewLeavesOut() throws {
        let b = try Box()
        try b.say(long + "the zebra_crossing is Café red " + long, id: "1")
        try b.say("a short zebra", id: "2")
        #expect(try b.find("zebra").count == 1)
        try b.store.saveFullText()
        let both = try b.find("ZEBRA")
        #expect(both.count == 2 && both[0].excerpt == nil)
        #expect(both[1].excerpt?.contains("the zebra_crossing is Café red") == true)
        // Words in order, the last unfinished; parts of words still match in previews.
        #expect(try b.find("crossing is caf").count == 1 && b.find("red the").isEmpty && b.find("hort zeb").count == 1)
        // Nothing typed is an operator or an error.
        for odd in ["\"", "zebra OR", "NOT zebra", "input:zebra", "(", "*", "🦓", "'; DROP TABLE words"] { _ = try b.find(odd) }
        #expect(try b.find("filler OR zebra").isEmpty)
    }

    @Test func aForkFindsItsCopy() throws {
        let b = try Box()
        try b.say(long + "needle", id: "1")
        try b.say(long + "needle", id: "1", file: "s2")
        try b.store.saveFullText()
        #expect(try b.find("needle").map(\.session) == ["claudeCode:s1"])
        #expect(try b.find("needle", session: "claudeCode:s2").count == 1)
    }

    @Test func theIndexGoesWithTheCopies() throws {
        let b = try Box()
        try b.say(long + "secretword", id: "1")
        try b.store.saveFullText()
        #expect(try b.find("secretword").count == 1)
        try b.store.deleteFullText()
        #expect(try b.find("secretword").isEmpty)
        let file = try Data(contentsOf: b.dir.appendingPathComponent("db/conversations.sqlite"))
        #expect(file.range(of: Data("secretword".utf8)) == nil)
    }

    @Test func aRewrittenFileIsFoundByItsNewTextOnly() throws {
        let b = try Box()
        try b.say(long + "oldword " + long, id: "1")
        try b.store.saveFullText()
        try FileManager.default.removeItem(atPath: b.dir.path + "/projects/p/s1.jsonl")
        try b.say(long + "newword", id: "1")
        try b.store.saveFullText()
        #expect(try b.find("oldword").isEmpty && b.find("newword").count == 1)
    }

    @Test func copiesFromAnOlderVersionAreAdded() throws {
        let b = try Box()
        try b.say(long + "needle", id: "1")
        try b.store.saveFullText()
        try b.store.archive.forgetWords()
        #expect(try b.find("needle").isEmpty)
        #expect(try b.store.saveFullText() == 1 && b.store.saveFullText() == 0)
        #expect(try b.find("needle").count == 1)
    }
}
