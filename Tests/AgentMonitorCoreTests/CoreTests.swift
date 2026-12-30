import Foundation
import GRDB
import Testing

@testable import AgentMonitorCore

/// A throwaway Claude projects folder and database.
private final class Sandbox {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("agentmon-\(UUID())")
    let store: Store
    let indexer: Indexer
    var transcript: String { dir.path + "/projects/p/s1.jsonl" }

    init() throws {
        try FileManager.default.createDirectory(
            atPath: dir.path + "/projects/p/s1/subagents", withIntermediateDirectories: true)
        store = try Store(url: dir.appendingPathComponent("db/h.sqlite"))
        indexer = Indexer(store: store, adapters: [ClaudeAdapter(root: dir.path + "/projects")])
    }
    deinit { try? FileManager.default.removeItem(at: dir) }

    func append(_ s: String, to path: String? = nil) throws {
        let p = path ?? transcript
        if !FileManager.default.fileExists(atPath: p) { FileManager.default.createFile(atPath: p, contents: nil) }
        let h = try FileHandle(forWritingTo: URL(fileURLWithPath: p))
        try h.seekToEnd()
        try h.write(contentsOf: Data(s.utf8))
        try h.close()
    }
    func events(_ kind: EventKind) throws -> [EventRow] {
        var f = Store.EventFilter()
        f.kinds = [kind]
        return try store.events(f)
    }
}

private func assistant(_ id: String, _ block: String, output: Int, second: Int = 1) -> String {
    #"{"type":"assistant","timestamp":"2026-12-25T10:00:0\#(second).000Z","cwd":"/w/app","message":{"id":"\#(id)","model":"claude-opus-5-6","content":[\#(block)],"usage":{"input_tokens":100,"cache_read_input_tokens":1000,"cache_creation_input_tokens":0,"output_tokens":\#(output)}}}"#
        + "\n"
}
private let call = #"{"type":"tool_use","id":"t1","name":"Bash","input":{"command":"ls"}}"#
private func result(error: Bool = false) -> String {
    #"{"type":"user","timestamp":"2026-12-25T10:00:03.500Z","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"t1","is_error":\#(error),"content":"file.txt"}]},"permissionDecision":{"decision":"accept","source":"config","reasonType":"rule"}}"#
        + "\n"
}

@Test func usageRepeatedAcrossRowsCountsOnce() throws {
    let b = try Sandbox()
    try b.append(assistant("m1", #"{"type":"text","text":"hi"}"#, output: 5))
    try b.append(assistant("m1", call, output: 50))
    try b.indexer.update()
    let s = try #require(try b.store.sessions().first)
    #expect(s.tokensOut == 50)
    #expect(s.tokensIn == 100)
    #expect(s.tokensCached == 1000)
    #expect(s.contextTokens == 1150)
    // 100 x $4 + 1000 x $0.20 + 50 x $20, per million
    #expect(abs((s.cost ?? 0) - 0.0016) < 1e-9)
}

@Test func toolCallIsJoinedToItsResult() throws {
    let b = try Sandbox()
    try b.append(assistant("m1", call, output: 5))
    try b.indexer.update()
    #expect(try b.events(.tool).first?.status == "running")
    try b.append(result(error: true))
    try b.indexer.update()
    let e = try #require(try b.events(.tool).first)
    #expect(e.status == "error")
    #expect(e.durationMS == 2500)
    #expect(e.result == "file.txt")
    #expect(e.decision == "accept by rule")
    let d = EventDetail.load(e)
    #expect(d.isComplete && d.input.contains("ls") && d.output == "file.txt")
}

@Test func halfWrittenLineWaitsForItsEnd() throws {
    let b = try Sandbox()
    let line = assistant("m1", #"{"type":"text","text":"hello"}"#, output: 5)
    try b.append(String(line.prefix(80)))
    try b.indexer.update()
    #expect(try b.events(.reply).isEmpty)
    try b.append(String(line.dropFirst(80)))
    try b.indexer.update()
    try b.indexer.update()
    #expect(try b.events(.reply).map(\.preview) == ["hello"])
}

@Test func rewrittenFileIsReadAgainWithoutDuplicates() throws {
    let b = try Sandbox()
    try b.append(assistant("m1", #"{"type":"text","text":"one"}"#, output: 5))
    try b.append(assistant("m2", #"{"type":"text","text":"two"}"#, output: 5))
    try b.indexer.update()
    try Data(assistant("m3", #"{"type":"text","text":"three"}"#, output: 7).utf8)
        .write(to: URL(fileURLWithPath: b.transcript))
    try b.indexer.update()
    #expect(try b.events(.reply).map(\.preview) == ["three"])
    #expect(try b.store.sessions().first?.tokensOut == 7)
}

@Test func progressSurvivesRestart() throws {
    let b = try Sandbox()
    try b.append(assistant("m1", #"{"type":"text","text":"one"}"#, output: 5))
    try b.indexer.update()
    let again = Indexer(store: b.store, adapters: [ClaudeAdapter(root: b.dir.path + "/projects")])
    #expect(try again.update().changed == false)
    #expect(try b.events(.reply).count == 1)
}

@Test func compactionResetsTheBreakdown() throws {
    let b = try Sandbox()
    try b.append(
        #"{"type":"user","timestamp":"2026-12-25T10:00:00.000Z","message":{"content":"\#(String(repeating: "x", count: 4000))"}}"# + "\n")
    try b.append(
        #"{"type":"system","subtype":"compact_boundary","timestamp":"2026-12-25T10:00:01.000Z","compactMetadata":{"trigger":"auto","preTokens":9000,"postTokens":700}}"#
            + "\n")
    try b.indexer.update()
    let c = try #require(try b.store.context(session: "claudeCode:s1"))
    #expect(c.total == 700)
    #expect(c.compactions == 1 && c.lastCompactionAt == 9000)
    #expect(c.slices.map(\.name) == ["Compaction summary"])
}

@Test func subagentUsageBelongsToItsParentSession() throws {
    let b = try Sandbox()
    try b.append(assistant("m1", #"{"type":"text","text":"hi"}"#, output: 5))
    try b.append(assistant("m2", call, output: 9), to: b.dir.path + "/projects/p/s1/subagents/agent-a.jsonl")
    try Data(#"{"agentType":"Explore","description":"Find it"}"#.utf8)
        .write(to: b.dir.appendingPathComponent("projects/p/s1/subagents/agent-a.meta.json"))
    try b.indexer.update()
    let s = try b.store.sessions()
    #expect(s.count == 1 && s[0].tokensOut == 14 && s[0].subagents == 1)
    let a = try #require(try b.store.subagents(session: s[0].id).first)
    #expect(a.type == "Explore" && a.toolCalls == 1)
    // The parent's context must not include the subagent's.
    #expect(s[0].contextTokens == 1105)
}

@Test func priceTiersAndUnknownModels() {
    let small = Pricing.cost(model: "claude-haiku-5-5", input: 100_000, write5m: 0, write1h: 0, read: 0, output: 0)
    let large = Pricing.cost(model: "claude-haiku-5-5", input: 50_000, write5m: 0, write1h: 0, read: 50_001, output: 0)
    #expect(abs(small! - 0.01) < 1e-9)
    #expect(abs(large! - (0.025 + 50_001 * 0.05 / 1e6)) < 1e-9)
    #expect(Pricing.cost(model: "no-such-model", input: 1, write5m: 0, write1h: 0, read: 0, output: 1) == nil)
    #expect(Pricing.contextWindow(model: "claude-opus-4-5") == 200_000)
    #expect(Pricing.contextWindow(model: "claude-opus-5-6") == 1_000_000)
    #expect(Pricing.contextWindow(model: "claude-haiku-4-5-20251001") == 200_000)
}

@Test func processNamesMapToAgents() {
    #expect(
        ProcessSampler.client(path: "/u/.local/share/claude/versions/1/claude.app/Contents/MacOS/claude", comm: "claude") == .claudeCode)
    #expect(ProcessSampler.client(path: "/u/.local/share/claude/versions/2.1.358", comm: "2.1.358") == .claudeCode)
    #expect(ProcessSampler.client(path: "/Applications/Claude.app/Contents/MacOS/Claude", comm: "Claude") == .claudeDesktop)
    #expect(ProcessSampler.client(path: "/Applications/Grok Build.app/Contents/MacOS/Cursor", comm: "Cursor") == .grokDesktop)
    #expect(ProcessSampler.client(path: "/System/Library/x/CursorUIViewService", comm: "CursorUIViewServi") == nil)
}

@Test func reusedProcessIDIsNotMatched() throws {
    let b = try Sandbox()
    try b.append(assistant("m1", call, output: 5))
    try b.indexer.update()
    let now = Date()
    let p = AgentProcess(
        pid: 9, ppid: 1, root: 9, name: "claude", role: "Agent", client: .claudeCode, cwd: "/other",
        started: now, cpu: 1, memory: 1, watts: 0, threads: 1, session: nil)
    let sessions = try b.store.sessions()
    let stale = Live.Registered(pid: 9, sessionID: "s1", status: "busy", started: now.timeIntervalSince1970 - 900)
    #expect(Live.join(sessions: sessions, processes: [p], registry: [stale], now: now).processes[0].session == nil)
    let fresh = Live.Registered(pid: 9, sessionID: "s1", status: "busy", started: now.timeIntervalSince1970 + 1)
    let joined = Live.join(sessions: sessions, processes: [p], registry: [fresh], now: now)
    #expect(joined.sessions[0].status == .working && joined.sessions[0].cpu == 1)
    // Claude Code's background service in the folder of a session that has ended is not that session.
    var ended = sessions[0]
    var service = p
    (ended.last, service.cwd, service.started) = (now - 600, ended.cwd, now - 3600)
    #expect(Live.join(sessions: [ended], processes: [service], registry: [], now: now).sessions[0].pid == 9)
    let r = Live.join(sessions: [ended], processes: [service], registry: [], hasRegistry: true, now: now).sessions[0]
    #expect(r.pid == nil && r.status == .ended)
}

@Test func forkedHistoryIsCountedOnceForTheOriginal() throws {
    let b = try Sandbox()
    let shared = assistant("m1", call, output: 5) + result()
    try b.append(shared)
    Thread.sleep(forTimeInterval: 0.02)
    let fork = b.dir.path + "/projects/p/a-fork.jsonl"
    try b.append(shared + assistant("m9", #"{"type":"text","text":"new"}"#, output: 3, second: 9), to: fork)
    try b.indexer.update()
    let s = Dictionary(uniqueKeysWithValues: try b.store.sessions().map { ($0.nativeID, $0) })
    #expect(s["s1"]?.tokensOut == 5 && s["a-fork"]?.tokensOut == 3)
    // The fork still shows its whole history, but the call counts for the original only, like its cost.
    #expect(s["a-fork"]?.toolCalls == 0 && s["a-fork"]?.copiedCalls == 1 && s["s1"]?.toolCalls == 1)
    #expect(try b.store.toolStats(since: .distantPast).map(\.calls) == [1])
    #expect(try b.events(.tool).count == 1)
}

@Test func sessionsStandUnderTheOneTheyWereCopiedFrom() throws {
    let b = try Sandbox()
    func did(_ n: Int) -> String { assistant("m\(n)", call.replacingOccurrences(of: #""t1""#, with: "\"call\(n)\""), output: 5, second: n) }
    let first = did(1)
    let second = did(2)
    try b.append(first)
    Thread.sleep(forTimeInterval: 0.02)
    try b.append(first + second, to: b.dir.path + "/projects/p/fork.jsonl")
    Thread.sleep(forTimeInterval: 0.02)
    // A copy of the copy holds calls of both.
    try b.append(first + second + did(3), to: b.dir.path + "/projects/p/again.jsonl")
    try b.indexer.update()
    let sessions = try b.store.sessions()
    let s = Dictionary(uniqueKeysWithValues: sessions.map { ($0.nativeID, $0.parent) })
    #expect(s["s1"] == .some(nil) && s["fork"] == "claudeCode:s1" && s["again"] == "claudeCode:fork")
    #expect(SessionTree.items(sessions).map { "\($0.session.nativeID) \($0.depth) \($0.children)" } == ["s1 0 1", "fork 1 1", "again 2 0"])
}

@Test func theTreeKeepsEverySessionOnce() throws {
    let b = try Sandbox()
    try b.append(assistant("m1", call, output: 5))
    try b.indexer.update()
    let one = try #require(try b.store.sessions().first)
    func row(_ id: String, _ parent: String? = nil) -> SessionRow {
        var s = one
        (s.id, s.parent) = (id, parent)
        return s
    }
    func tree(_ s: [SessionRow], _ folded: Set<String> = []) -> [String] {
        SessionTree.items(s, folded: folded).map { String(repeating: "-", count: $0.depth) + $0.id }
    }
    // The parent moves up to its newest child, and the others keep their order.
    let all = [row("child", "old"), row("new"), row("second", "old"), row("old"), row("last")]
    #expect(tree(all) == ["old", "-child", "-second", "new", "last"])
    #expect(tree(all, ["old"]) == ["old", "new", "last"])
    // The parent is filtered out, or gone.
    #expect(tree([row("child", "old"), row("new")]) == ["child", "new"])
    // Links that go round in a circle hide nothing.
    #expect(Set(tree([row("a", "b"), row("b", "a"), row("c", "a"), row("d", "d")])).count == 4)
}

/// The original also notes when each call really started, and a fork may leave those lines out.
@Test func forkedCallIsCountedOnceWhenTheOriginalStartedLater() throws {
    let b = try Sandbox()
    let id = "toolu_01AbCdEfGhIjKlMnOp"
    let long = { (s: String) in s.replacingOccurrences(of: #""t1""#, with: "\"\(id)\"") }
    let asked = long(assistant("m1", call, output: 5))
    let back = long(result())
    #expect(asked.contains(id) && back.contains(id))
    try b.append(
        asked
            + "{\"type\":\"call-started\",\"toolUseId\":\"\(id)\",\"name\":\"Bash\",\"input\":{\"command\":\"ls\"},\"timestamp\":\"2026-12-25T10:00:01.400Z\"}\n"
            + back)
    Thread.sleep(forTimeInterval: 0.02)
    try b.append(asked + back, to: b.dir.path + "/projects/p/a-fork.jsonl")
    try b.indexer.update()
    #expect(try b.store.toolStats(since: .distantPast).map(\.calls) == [1])
    #expect(try b.store.sessions().map(\.toolCalls).sorted() == [0, 1])
    // History saved before this was noticed is put right.
    try b.store.pool.write {
        try $0.execute(
            sql:
                "UPDATE events SET copied = 0; DROP INDEX events_copies; ALTER TABLE usage DROP COLUMN write1h; DELETE FROM grdb_migrations WHERE identifier = 'v12'"
        )
    }
    #expect(try b.store.toolStats(since: .distantPast).map(\.calls) == [2])
    let again = try Store(url: URL(fileURLWithPath: b.store.pool.path))
    #expect(try again.toolStats(since: .distantPast).map(\.calls) == [1])
    #expect(try again.sessions().first { $0.nativeID == "s1" }?.copiedCalls == 0)
}

@Test func approvalClearsWhenTheCallReturnsButNotOnHookRows() throws {
    let b = try Sandbox()
    try b.append(assistant("m1", call, output: 5))
    try b.indexer.update()
    let asked = Date(timeIntervalSince1970: Parse.date("2026-12-25T10:00:02.000Z")!)
    #expect(try b.store.unansweredCall(session: "claudeCode:s1") == "Bash: ls")
    try b.append(
        #"{"type":"attachment","timestamp":"2026-12-25T10:00:03.000Z","attachment":{"type":"hook_success","hookName":"Notification","hookEvent":"Notification","exitCode":0}}"#
            + "\n")
    try b.indexer.update()
    #expect(try b.store.hasProgress(session: "claudeCode:s1", since: asked) == false)
    try b.append(result())
    try b.indexer.update()
    #expect(try b.store.hasProgress(session: "claudeCode:s1", since: asked))
    #expect(try b.store.unansweredCall(session: "claudeCode:s1") == nil)
}

private func reading(_ k: AlertKind, _ v: Double, key: String = "a") -> AlertReading {
    AlertReading(kind: k, key: key, name: "Agent", session: nil, value: v)
}

@Test func cpuAlertNeedsFiveMinutesAndIgnoresShortDips() {
    let s = AlertSettings()
    let t = Date()
    // Samples arrive every two seconds; one 20 second dip must not restart the clock.
    var fired: [Double] = []
    var e2 = AlertEngine()
    for sec in stride(from: 0.0, through: 900, by: 2) {
        let v = (100...120).contains(sec) ? 10.0 : 250.0
        if !e2.evaluate([reading(.cpu, v)], settings: s, now: t + sec).isEmpty { fired.append(sec) }
    }
    #expect(fired == [300])
}

@Test func longDipRestartsTheClock() {
    var e = AlertEngine()
    var fired: [Double] = []
    for sec in stride(from: 0.0, through: 700, by: 2) {
        let v = (200...240).contains(sec) ? 10.0 : 250.0
        if !e.evaluate([reading(.cpu, v)], settings: AlertSettings(), now: Date(timeIntervalSince1970: sec)).isEmpty { fired.append(sec) }
    }
    #expect(fired == [542])
}

@Test func alertsDoNotRepeatAfterRestartUntilCooldownEnds() {
    let now = Date()
    let id = AlertEngine.id(.context, "a")
    var recent = AlertEngine(lastFired: [id: now - 600])
    #expect(recent.evaluate([reading(.context, 95)], settings: AlertSettings(), now: now).isEmpty)
    var old = AlertEngine(lastFired: [id: now - 3700])
    #expect(old.evaluate([reading(.context, 95)], settings: AlertSettings(), now: now).count == 1)
}

@Test func disabledAlertsStaySilent() {
    var e = AlertEngine()
    var s = AlertSettings()
    s.enabled.remove(.context)
    #expect(e.evaluate([reading(.context, 99)], settings: s).isEmpty)
}

@Test func costAlertsOncePerDayAndAgainIfTheLimitIsRaised() {
    var e = AlertEngine()
    var s = AlertSettings()
    let noon = Calendar.current.date(bySettingHour: 12, minute: 0, second: 0, of: Date())!
    func check(_ cost: Double, _ now: Date) -> Int {
        e.evaluate(AlertEngine.readings(sessions: [], processes: [], costToday: api(cost), settings: s, now: now), settings: s, now: now)
            .count
    }
    #expect(check(199, noon) == 0)
    #expect(check(201, noon + 60) == 1)
    #expect(check(230, noon + 7200) == 0)
    s.dailyCost = 250
    #expect(check(251, noon + 7300) == 1)
    #expect(check(251, noon + 86400) == 1)
}

@Test func contextLimitIsWhereTheAgentReallyCompacts() throws {
    let b = try Sandbox()
    for (i, before) in [300_000, 370_000, 390_000].enumerated() {
        try b.append(
            assistant("m\(i)", #"{"type":"text","text":"hi \#(i)"}"#, output: 5)
                + #"{"type":"system","subtype":"compact_boundary","timestamp":"2026-12-25T10:00:02.000Z","compactMetadata":{"trigger":"auto","preTokens":\#(before),"postTokens":20000}}"#
                + "\n",
            to: b.dir.path + "/projects/p/c\(i).jsonl")
    }
    try b.indexer.update()
    let s = try #require(try b.store.sessions().first)
    #expect(s.contextWindow == 1_000_000 && s.contextLimit == 370_000)
}

@Test func firedAlertsAreStored() throws {
    let b = try Sandbox()
    let a = FiredAlert(ts: Date(), kind: .cost, key: "k", session: nil, title: "T", body: "B")
    try b.store.record([a])
    #expect(try b.store.alerts().map(\.title) == ["T"])
    #expect(try b.store.lastFired().keys.contains("cost:k"))
}

@Test func modelsKeepTheirColourPosition() {
    let now = Date()
    func use(_ m: String, _ n: Int, daysAgo: Double = 0) -> ModelUse { ModelUse(model: m, requests: n, last: now - daysAgo * 86400) }
    let first = ColorSlots.assign(existing: [], uses: [use("a", 1), use("b", 9), use("c", 5, daysAgo: 40)], count: 3)
    #expect(first == ["b", "c", "a"])
    // A change in ranking does not move anyone.
    #expect(ColorSlots.assign(existing: first, uses: [use("a", 99), use("b", 9), use("c", 5, daysAgo: 40)], count: 3) == first)
    // A new model takes the position of the one unused the longest.
    #expect(
        ColorSlots.assign(existing: first, uses: [use("a", 99), use("b", 9), use("c", 5, daysAgo: 40), use("d", 1)], count: 3) == [
            "b", "d", "a",
        ])
    // With no room, models already holding a position keep it.
    #expect(
        ColorSlots.assign(existing: ["b", "d", "a"], uses: [use("a", 1), use("b", 1), use("d", 1), use("e", 500)], count: 3) == [
            "b", "d", "a",
        ])
}

private func api(_ v: Double) -> BillingSplit {
    var b = BillingSplit()
    b.api = v
    return b
}

@Test func signInFollowsClaudeCodesOwnOrder() {
    let max = ClaudeAccount(
        json: Data(
            #"{"oauthAccount":{"organizationType":"claude_max","billingType":"stripe_subscription","subscriptionCreatedAt":"2026-12-06T00:56:48.477230Z","hasExtraUsageEnabled":false}}"#
                .utf8))
    let console = ClaudeAccount(json: Data(#"{"oauthAccount":{"organizationType":"api_individual","billingType":"prepaid"}}"#.utf8))
    #expect(max?.plan == "Claude Max" && max?.isSubscription == true && max?.since != nil)
    #expect(SignIn.billing([], account: max) == .subscription)
    #expect(SignIn.billing(["ANTHROPIC_API_KEY"], account: max) == .api)
    #expect(SignIn.billing(["CLAUDE_CODE_USE_BEDROCK", "CLAUDE_CODE_OAUTH_TOKEN"], account: max) == .api)
    #expect(SignIn.billing(["CLAUDE_CODE_OAUTH_TOKEN"], account: nil) == .subscription)
    #expect(SignIn.billing([], account: console) == .api)
    #expect(SignIn.billing([], account: nil) == .unknown)
    #expect(ClaudeAccount(json: Data("{}".utf8)) == nil)
}

@Test func onlyTheNamesOfSignInVariablesAreRead() {
    func block(_ args: [String], _ env: [String]) -> [UInt8] {
        withUnsafeBytes(of: Int32(args.count)) { Array($0) } + Array("/bin/x".utf8) + [0, 0, 0]
            + (args + env).flatMap { Array($0.utf8) + [0] }
    }
    // An argument that looks like a variable does not count, and neither does one switched off.
    let b = block(["x", "ANTHROPIC_API_KEY=arg"], ["PATH=/bin", "CLAUDE_CODE_USE_VERTEX=0", "CLAUDE_CODE_USE_BEDROCK=1"])
    #expect(SignIn.variables(inProcessArguments: b) == ["CLAUDE_CODE_USE_BEDROCK"])
    #expect(SignIn.variables(inProcessArguments: []) == [])
}

@Test func costIsSplitByHowEachPartWasSignedIn() throws {
    let b = try Sandbox()
    try b.append(assistant("m1", #"{"type":"text","text":"a"}"#, output: 1000, second: 1))
    try b.append(assistant("m2", #"{"type":"text","text":"b"}"#, output: 1000, second: 5))
    try b.indexer.update()
    let start = Date(timeIntervalSince1970: Parse.date("2026-12-25T10:00:00.000Z")!)
    let all = try b.store.billing(since: .distantPast, planSince: nil)
    #expect(all.unknown > 0 && all.subscription == 0)
    let assumed = try b.store.billing(since: .distantPast, planSince: start)
    #expect(assumed.assumed == all.unknown && assumed.subscription == all.unknown)
    // The plan began after this usage, so it cannot have covered it.
    #expect(try b.store.billing(since: .distantPast, planSince: start + 60).unknown == all.unknown)

    // On the plan from the start, then switched to an API key between the two messages.
    #expect(try b.store.saveBilling(session: "claudeCode:s1", kind: .subscription, processStarted: start, now: start + 1))
    #expect(try b.store.saveBilling(session: "claudeCode:s1", kind: .subscription, processStarted: start, now: start + 2) == false)
    #expect(try b.store.saveBilling(session: "claudeCode:s1", kind: .api, processStarted: start, now: start + 3))
    let split = try b.store.billing(since: .distantPast, planSince: start)
    #expect(split.api > 0 && split.api == split.subscription && split.assumed == 0)
    #expect(try b.store.sessions().first?.billing == .api)
}

@Test func planMonthStartsOnTheSubscriptionDay() throws {
    var a = try #require(ClaudeAccount(json: Data(#"{"oauthAccount":{"organizationType":"claude_max"}}"#.utf8)))
    let day = { (s: String) in Date(timeIntervalSince1970: Parse.date(s + "T12:00:00.000Z")!) }
    a.since = day("2026-10-06")
    #expect(Calendar.current.isDate(a.monthStart(now: day("2026-12-25"))!, inSameDayAs: day("2026-12-06")))
    #expect(Calendar.current.isDate(a.monthStart(now: day("2026-12-05"))!, inSameDayAs: day("2026-11-06")))
}

@Test func planUsageDoesNotTriggerTheCostAlertUnlessIncluded() throws {
    var s = try JSONDecoder().decode(
        AlertSettings.self, from: Data(#"{"enabled":["cost"],"cpuPercent":150,"memoryGB":4,"contextPercent":90,"dailyCost":20}"#.utf8))
    #expect(s.cpuPercent == 150 && s.costIncludesPlan == nil)
    var used = BillingSplit()
    used.subscription = 500
    func fires() -> Int {
        var e = AlertEngine()
        return e.evaluate(AlertEngine.readings(sessions: [], processes: [], costToday: used, settings: s), settings: s).count
    }
    #expect(fires() == 0)
    s.costIncludesPlan = true
    #expect(fires() == 1)
}

@Test func anAlertThatFiredTwiceLoadsItsLatestTime() throws {
    let b = try Sandbox()
    let now = Date()
    for ago in [600.0, 60] {
        try b.store.record([FiredAlert(ts: now - ago, kind: .needsYou, key: "s", session: "s", title: "T", body: "B")])
    }
    let last = try b.store.lastFired()
    #expect(last.count == 1)
    #expect(abs(try #require(last["needsYou:s"]).timeIntervalSince(now) + 60) < 1)
}

@Test func longTextIsReadableAfterTheAgentDeletesItsFile() throws {
    let b = try Sandbox()
    let long = String(repeating: "word ", count: 2000)
    let output = String(repeating: "line ", count: 3000)
    try b.append(assistant("m1", #"{"type":"tool_use","id":"t1","name":"Bash","input":{"command":"\#(long)"}}"#, output: 5))
    try b.indexer.update()
    #expect(try b.store.saveFullText() == 1)
    // The result arrives after the call was saved, so the row is looked at again.
    try b.append(result().replacingOccurrences(of: "file.txt", with: output))
    try b.append(#"{"type":"user","timestamp":"2026-12-25T10:00:05.000Z","message":{"role":"user","content":"short"}}"# + "\n")
    try b.indexer.update()
    #expect(try b.store.saveFullText() == 2)
    #expect(try b.store.saveFullText() == 0)
    let e = try #require(try b.events(.tool).first)
    let before = b.store.detail(e)
    try FileManager.default.removeItem(atPath: b.transcript)
    let after = b.store.detail(e)
    #expect(after.isComplete && after.input == before.input && after.output == output)
    #expect(after.input.contains(long))
    #expect(b.store.detail(try #require(try b.events(.prompt).first)).isComplete)

    try b.store.deleteFullText()
    let short = b.store.detail(e)
    #expect(!short.isComplete && short.output.count < 1600)
    // Nothing is saved again until it is turned back on.
    #expect(try b.store.saveFullText() == 0)
    b.store.setSavesFullText(true)
    #expect(try b.store.saveFullText() == 2)
}

@Test func aForkReadsTheOriginalsSavedText() throws {
    let b = try Sandbox()
    let row = assistant("m1", #"{"type":"text","text":"\#(String(repeating: "word ", count: 2000))"}"#, output: 5)
    try b.append(row)
    try b.indexer.update()
    let fork = b.dir.path + "/projects/p/s2.jsonl"
    try b.append(row, to: fork)
    try b.indexer.update()
    try b.store.saveFullText()
    try FileManager.default.removeItem(atPath: fork)
    try FileManager.default.removeItem(atPath: b.transcript)
    var f = Store.EventFilter()
    f.session = "claudeCode:s2"
    let d = b.store.detail(try #require(try b.store.events(f).first))
    #expect(d.isComplete && d.input.count == 10_000)
}

@Test func aRewrittenFileDropsItsSavedText() throws {
    let b = try Sandbox()
    try b.append(assistant("m1", #"{"type":"text","text":"\#(String(repeating: "old ", count: 2000))"}"#, output: 5))
    try b.indexer.update()
    try b.store.saveFullText()
    try FileManager.default.removeItem(atPath: b.transcript)
    try b.append(assistant("m2", #"{"type":"text","text":"new"}"#, output: 5))
    try b.indexer.update()
    try b.store.saveFullText()
    #expect(b.store.detail(try #require(try b.events(.reply).first)).input == "new")
}

private func session(status: SessionStatus = .working, estimated: Bool = false, quietFor minutes: Double, now: Date) throws -> SessionRow {
    let b = try Sandbox()
    try b.append(assistant("m1", call, output: 5))
    try b.indexer.update()
    var s = try #require(try b.store.sessions().first)
    s.status = status
    s.statusIsEstimated = estimated
    s.pid = 10
    s.lastActivity = now - minutes * 60
    return s
}
private func process(_ pid: Int32, cpu: Double) -> AgentProcess {
    AgentProcess(
        pid: pid, ppid: 1, root: 10, name: "x", role: "", client: .claudeCode, cwd: "", started: Date(timeIntervalSince1970: 0), cpu: cpu,
        memory: 0,
        watts: 0, threads: 1)
}

@Test func onlySilentWorkingAgentsCountAsStuck() throws {
    let now = Date()
    func stuck(_ s: SessionRow, child: Double = 0, current: Bool = true) -> Double? {
        AlertEngine.readings(
            sessions: [s], processes: [process(10, cpu: 50), process(11, cpu: child)], costToday: BillingSplit(), settings: AlertSettings(),
            historyIsCurrent: current, now: now
        ).first { $0.kind == .stuck }?.value
    }
    let quiet = try session(quietFor: 20, now: now)
    #expect(abs((stuck(quiet) ?? 0) - 20) < 0.01)
    // A build it started is busy, so it is waiting rather than stuck.
    #expect(stuck(quiet, child: 80) == nil)
    #expect(stuck(quiet, current: false) == nil)
    #expect(stuck(try session(status: .idle, quietFor: 20, now: now)) == nil)
    #expect(stuck(try session(status: .needsYou, quietFor: 20, now: now)) == nil)
    #expect(stuck(try session(estimated: true, quietFor: 20, now: now)) == nil)
}

@Test func aBusySubagentKeepsItsSessionActive() throws {
    let b = try Sandbox()
    try b.append(assistant("m1", call, output: 5, second: 1))
    try b.append(assistant("m2", call, output: 5, second: 8), to: b.dir.path + "/projects/p/s1/subagents/agent-a.jsonl")
    try b.indexer.update()
    let s = try #require(try b.store.sessions().first)
    #expect(s.lastActivity.timeIntervalSince(s.last) == 7)
}

@Test func failuresAreCountedPerSessionAndAlertOnce() throws {
    let b = try Sandbox()
    try b.append(assistant("m1", call, output: 5) + result(error: true))
    try b.indexer.update()
    #expect(try b.store.failures(since: .distantPast) == ["claudeCode:s1": 1])
    #expect(try b.store.failures(since: Date(timeIntervalSince1970: 4e9)).isEmpty)
    var e = AlertEngine()
    let s = AlertSettings()
    let t = Date()
    #expect(e.evaluate([reading(.failures, 4)], settings: s, now: t).isEmpty)
    #expect(e.evaluate([reading(.failures, 5)], settings: s, now: t + 2).count == 1)
    #expect(e.evaluate([reading(.failures, 6)], settings: s, now: t + 4).isEmpty)
}

@Test func savedAlertSettingsGainNewKindsButKeepChoices() throws {
    // As saved by the version before stuck and failure alerts existed.
    let old = #"{"enabled":["needsYou","cpu","memory","cost"],"cpuPercent":300,"memoryGB":8,"contextPercent":80,"dailyCost":50}"#
    var s = try JSONDecoder().decode(AlertSettings.self, from: Data(old.utf8))
    #expect(s.enabled == [.needsYou, .cpu, .memory, .cost, .stuck, .failures, .budget, .planLimit, .loop])
    #expect(s.cpuPercent == 300 && s.dailyCost == 50 && s.stuckMinutes == 15)
    s.enabled.remove(.stuck)
    #expect(try JSONDecoder().decode(AlertSettings.self, from: JSONEncoder().encode(s)) == s)
}

@Test func alertsAreMarkedAsSeen() throws {
    let b = try Sandbox()
    for (i, k) in [AlertKind.cost, .needsYou, .stuck].enumerated() {
        try b.store.record([FiredAlert(ts: Date() + Double(i), kind: k, key: "k", session: "s", title: k.rawValue, body: "")])
    }
    #expect(try b.store.unseenAlerts() == 3)
    try b.store.markAnswered(session: "s")
    #expect(try b.store.alerts().map(\.seen) == [false, true, false])
    try b.store.markSeen(row: try #require(try b.store.alerts().first?.row))
    #expect(try b.store.unseenAlerts() == 1)
    try b.store.markSeen()
    #expect(try b.store.unseenAlerts() == 0)
}

@Test func thePaletteNeedsEveryWordAndPrefersTitles() {
    let items = [("Fix the parser", "web"), ("Web pages", "app"), ("Sessions", "")]
    func find(_ q: String) -> [String] { QuickFind.rank(items, query: q, title: { $0.0 }, detail: { $0.1 }).map(\.0) }
    #expect(find("web") == ["Web pages", "Fix the parser"])
    #expect(find("parser web") == ["Fix the parser"])
    #expect(find("SÉS") == ["Sessions"])
    #expect(find("parser nothing").isEmpty)
}

@Test func contextAlertsSkipSessionsLeftAlone() throws {
    let now = Date()
    func alerts(_ minutes: Double) throws -> Int {
        var s = try session(status: .idle, quietFor: minutes, now: now)
        s.contextLimit = 1000
        return AlertEngine.readings(sessions: [s], processes: [], costToday: BillingSplit(), settings: AlertSettings(), now: now).filter {
            $0.kind == .context
        }.count
    }
    #expect(try alerts(5) == 1)
    #expect(try alerts(90) == 0)
}

@Test func longHookOutputIsKept() throws {
    let b = try Sandbox()
    let out = String(repeating: "note ", count: 1000)
    try b.append(
        #"{"type":"attachment","timestamp":"2026-12-25T10:00:01.000Z","attachment":{"type":"hook_success","hookName":"Start","hookEvent":"SessionStart","command":"run","stdout":"\#(out)","exitCode":0}}"#
            + "\n")
    try b.append(assistant("m1", call, output: 5))
    try b.indexer.update()
    try b.store.saveFullText()
    let e = try #require(try b.events(.hook).first)
    try FileManager.default.removeItem(atPath: b.transcript)
    #expect(b.store.detail(e).input == "run\n" + out)
}
