import Foundation
import Testing

@testable import AgentMonitorCore

@Suite struct BudgetTests {
    private final class Box {
        let dir = URL(fileURLWithPath: "/private/tmp/am-budget-\(UUID().uuidString.prefix(8))"), store: Store
        init() throws { store = try Store(url: dir.appendingPathComponent("h.sqlite")) }
        deinit { try? FileManager.default.removeItem(at: dir) }
        func add(_ session: String, _ client: AgentClient, _ cwd: String, branch: String = "", cost: Double, at: Date) throws {
            try store.pool.write { db in
                let f = SourceFile(client: client, path: "/x/\(session)", nativeID: session)
                let out = try Writer(db: db, file: f)
                var s = FileState()
                (s.cwd, s.branch, s.title, s.model) = (cwd, branch, session, "m")
                s.touch(at.timeIntervalSince1970)
                try out.save(s)
                try out.usage(
                    id: UUID().uuidString, ts: at.timeIntervalSince1970, model: "m", input: 1, write: 0, read: 0, output: 1, thinking: 0,
                    cost: cost)
            }
        }
    }
    private var utc: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = .gmt
        return c
    }
    private func day(_ s: String) -> Date { try! Date(s + "T12:00:00Z", strategy: .iso8601) }

    @Test func countsItsOwnPeriodProjectAndAgent() throws {
        let b = try Box()
        let now = day("2026-12-16")
        try b.add("a", .codex, "/w/one", cost: 70, at: day("2026-12-15"))
        try b.add("b", .claudeCode, "/w/two", cost: 7, at: day("2026-12-14"))
        try b.add("c", .codex, "/w/one", cost: 1000, at: day("2026-11-30"))
        var x = Budget()
        x.amount = 100
        let all = try b.store.state(x, planSince: nil, now: now, calendar: utc)
        // 77 in seven days is 11 a day, and half of the 16th and 15 more days are left.
        #expect(abs(all.spent - 77) < 0.001 && abs(all.projected - (77 + 11 * 15.5)) < 0.001 && all.willGoOver && !all.isOver)
        x.project = "/w/one"
        #expect(try b.store.state(x, planSince: nil, now: now, calendar: utc).spent == 70)
        x.client = .claudeCode
        #expect(try b.store.state(x, planSince: nil, now: now, calendar: utc).spent == 0)
        (x.project, x.countsPlan) = ("", false)
        // Covered by the plan, so there is no API charge.
        #expect(try b.store.state(x, planSince: .distantPast, now: now, calendar: utc).spent == 0)
        #expect(x.name == "Claude Code")
    }

    @Test func tellsOnceForThePaceAndOnceWhenUsedUp() {
        var b = Budget()
        var engine = AlertEngine()
        var settings = AlertSettings()
        (b.amount, b.period) = (100, .month)
        settings.budgets = [b]
        func fire(_ spent: Double, _ projected: Double) -> [String] {
            let s = BudgetState(
                budget: b, spent: spent, projected: projected, period: DateInterval(start: .now - 20 * 86400, duration: 30 * 86400))
            let r = AlertEngine.readings(sessions: [], processes: [], costToday: BillingSplit(), settings: settings, budgets: [s]).filter {
                $0.kind == .budget
            }
            return engine.evaluate(r, settings: settings).map(\.title)
        }
        #expect(fire(10, 50).isEmpty)
        #expect(fire(60, 120) == ["Your monthly budget may run out"] && fire(61, 121).isEmpty)
        #expect(fire(101, 130) == ["Your monthly budget is used up"] && fire(102, 130).isEmpty)
    }

    @Test func settingsFromBeforeBudgetsStillLoad() throws {
        let old = try JSONDecoder().decode(
            AlertSettings.self, from: Data(#"{"dailyCost":5,"known":["cost","cpu"],"enabled":["cost"]}"#.utf8))
        #expect(old.dailyCost == 5 && old.budgets.isEmpty && old.enabled.contains(.budget) && !old.enabled.contains(.cpu))
        var s = AlertSettings()
        var b = Budget()
        b.client = .codex
        s.budgets = [b]
        #expect(try JSONDecoder().decode(AlertSettings.self, from: JSONEncoder().encode(s)) == s)
    }

    @Test func plansLimitsComeFromTheAgents() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        guard
            case .limits(let l) = HookEvent(
                Data(
                    #"{"session_id":"s","rate_limits":{"five_hour":{"used_percentage":40.5,"resets_at":1800009000},"seven_day":{"used_percentage":10,"resets_at":1799999999}}}"#
                        .utf8), now: now)
        else {
            Issue.record("no limits")
            return
        }
        // The weekly one has already reset.
        #expect(l.count == 1 && l[0].window == "5 hours" && l[0].used == 40.5)
        // Half the window used 40.5%, so it lasts.
        #expect(l[0].runsOut == nil)
        var fast = l[0]
        fast.used = 80
        let end = try #require(fast.runsOut)
        #expect(end > now && end < fast.resets)
        let c = PlanLimit.codex(
            [
                "primary": ["used_percent": 12.0, "window_minutes": 300, "resets_at": 1_800_000_100], "secondary": NSNull(),
                "limit_id": "codex",
            ], ts: 1_800_000_000)
        #expect(c.count == 1 && c[0].client == .codex && c[0].name.isEmpty)

        let b = try Box()
        try b.store.save(l + c)
        var stale = l[0]
        (stale.used, stale.at) = (1, now - 60)
        try b.store.save([stale])
        #expect(try b.store.limits(now: now).map(\.used) == [40.5, 12])
        #expect(try b.store.limits(now: now + 5000).count == 1)
    }

    @Test func anIdleSessionsOldReportDoesNotLowerALimit() throws {
        let b = try Box()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func report(_ used: Double, _ after: Double, resets: Double = 9000) throws -> [Double] {
            try b.store.save([PlanLimit(client: .claudeCode, minutes: 300, used: used, resets: now + resets, at: now + after)])
            return try b.store.limits(now: now).map(\.used)
        }
        #expect(try report(10, 0) == [10])
        // Another session, whose last request was a while ago, reports later.
        #expect(try report(4, 1) == [10] && report(10, 2) == [10] && report(12, 3) == [12])
        #expect(try b.store.limits(now: now).first?.at == now + 3)
        // The next window starts low, and what is said of the one before no longer counts.
        #expect(try report(1, 4, resets: 27000) == [1] && report(12, 5) == [1])
    }

    @Test func exportsAreSafeInASpreadsheet() throws {
        let t = Reports.Table(columns: ["a", "b"], rows: [["a": "=HYPERLINK(\"x\")", "b": 1.5], ["a": "x,\ny", "b": NSNull()]])
        #expect(String(decoding: t.csv, as: UTF8.self) == "a,b\r\n\"'=HYPERLINK(\"\"x\"\")\",1.5\r\n\"x,\ny\",\r\n")
        let b = try Box()
        for i in 0..<230 { try b.add("s\(i)", .codex, "/w/one", branch: i == 0 ? "" : "main", cost: 1, at: .now - 60) }
        #expect(
            try Reports(store: b.store, includesText: true, most: 100_000).run("sessions", ["since": Date.distantPast, "limit": 100_000])
                .rows.count == 230)
        #expect(try Reports(store: b.store, includesText: true).run("sessions", ["limit": 100_000]).rows.count == 200)
        let g = try b.store.usage(since: .distantPast, by: .branch)
        #expect(Set(g.map(\.name)) == ["one: main", "one: no branch"])
    }
}

@Suite struct StatusLineTests {
    @Test(arguments: ["", "echo hi", "jq -r '.model' | sed 's/\"//' # note", "cat | wc -c"]) func keepsWhatTheStatusLineShows(_ old: String)
        throws
    {
        let home = URL(fileURLWithPath: "/private/tmp/am-line-\(UUID().uuidString.prefix(8))")
        let file = home.appendingPathComponent(".claude/settings.json")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let quoted = String(decoding: try JSONSerialization.data(withJSONObject: old, options: .fragmentsAllowed), as: UTF8.self)
        let before = old.isEmpty ? #"{"model":"x"}"# : #"{"model":"x","statusLine":{"type":"command","command":\#(quoted),"padding":2}}"#
        try Data(before.utf8).write(to: file)
        let setup = HookSetup(home: home.path)
        #expect(!setup.readsLimits)
        try setup.setReadsLimits(true)
        try setup.setReadsLimits(true)
        #expect(setup.readsLimits)
        let o = try #require(PluginContents.object(Data(contentsOf: file))).obj("statusLine")
        let input = Data(#"{"model":"Opus \"5\"","rate_limits":{}}"#.utf8)
        func run(_ c: String) throws -> Data {
            try Program.run("/bin/sh", ["-c", c], home: home.path, stdin: input, extra: ["HOME": home.path], timeout: 10).out
        }
        if !old.isEmpty {
            #expect(try run(o.str("command")) == run(old) && o.int("padding") == 2)
        } else {
            #expect(try run(o.str("command")).isEmpty)
        }
        try setup.setReadsLimits(false)
        #expect(
            NSDictionary(dictionary: PluginContents.object(try Data(contentsOf: file))!).isEqual(
                to: PluginContents.object(Data(before.utf8))!))
    }
}

@Suite struct StopTests {
    @Test func stopsOnlyTheProcessThatWasShown() throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sleep")
        p.arguments = ["30"]
        try p.run()
        defer { if p.isRunning { p.terminate() } }
        let i = try #require(ProcessPlace.info(p.processIdentifier))
        var a = AgentProcess(
            pid: p.processIdentifier, ppid: getpid(), root: p.processIdentifier, name: "sleep", role: "Agent", client: .codex, cwd: "",
            started: .distantPast, cpu: 0, memory: 0, watts: 0, threads: 1)
        // Another process with the same id.
        #expect(ProcessStop.stop([a]) == 0 && p.isRunning)
        a.started = Date(timeIntervalSince1970: Double(i.pbi_start_tvsec) + Double(i.pbi_start_tvusec) / 1e6)
        #expect(ProcessStop.isRunning(a) && ProcessStop.stop([a]) == 1)
        p.waitUntilExit()
        #expect(!ProcessStop.isRunning(a))
        // Never this app, whatever started it.
        let me = try #require(ProcessPlace.info(getpid()))
        (a.pid, a.root, a.started) = (
            getpid(), getpid(), Date(timeIntervalSince1970: Double(me.pbi_start_tvsec) + Double(me.pbi_start_tvusec) / 1e6)
        )
        #expect(ProcessStop.stop([a]) == 0)
    }
}
