import Foundation
import GRDB
import Testing

@testable import AgentMonitorCore

/// Costs that come from more than the requests in a log.
@Suite struct CostTests {
    private func folder() throws -> URL {
        let u = URL(fileURLWithPath: "/private/tmp/am-cost-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }
    private func add(_ text: String, _ u: URL) throws {
        try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(((try? String(contentsOf: u, encoding: .utf8)) ?? "").appending(text).utf8).write(to: u)
    }
    private func time(_ minute: Int) -> String { "2026-12-25T10:\(minute < 10 ? "0" : "")\(minute):00.000Z" }
    private func at(_ minute: Int) -> Double { Parse.date(time(minute))! }
    /// A request with a million new input tokens, which cost $4, unless other tokens are given.
    private func reply(_ id: String, _ minute: Int, input: Int = 1_000_000, write: Int = 0, read: Int = 0, tool: String = "") -> String {
        let content =
            tool.isEmpty ? #"{"type":"text","text":"hi"}"# : #"{"type":"tool_use","id":"\#(tool)","name":"Bash","input":{"command":"ls"}}"#
        return
            #"{"type":"assistant","timestamp":"\#(time(minute))","cwd":"/w/app","message":{"id":"\#(id)","model":"claude-opus-5-6","content":[\#(content)],"usage":{"input_tokens":\#(input),"cache_creation_input_tokens":\#(write),"cache_read_input_tokens":\#(read),"output_tokens":0}}}"#
            + "\n"
    }
    private func total(_ cost: Double, input: Int, output: Int = 0, started: Int = 0, model: String = "claude-opus-5-6[1m]") -> String {
        #"{"type":"cost-state","sessionId":"x","totalCostUSD":\#(cost),"startTime":\#(Int(at(started)) * 1000),"modelUsage":{"\#(model)":{"inputTokens":\#(input),"outputTokens":\#(output),"cacheReadInputTokens":0,"cacheCreationInputTokens":0,"costUSD":\#(cost)}}}"#
            + "\n"
    }
    private func setUp(_ dir: URL) throws -> (Store, Indexer) {
        let store = try Store(url: dir.appendingPathComponent("db/h.sqlite"))
        return (store, Indexer(store: store, adapters: [ClaudeAdapter(root: dir.path + "/p")]))
    }
    private func cost(_ s: Store, _ id: String = "s1") throws -> Double? { try s.sessions().first { $0.id == "claudeCode:" + id }?.cost }

    @Test func whatTheLogLeavesOutIsAddedOnce() throws {
        let dir = try folder()
        let log = dir.appendingPathComponent("p/-w-app/s1.jsonl")
        defer { try? FileManager.default.removeItem(at: dir) }
        try add(reply("m1", 1) + total(10, input: 2_000_000, output: 100_000), log)
        let (store, index) = try setUp(dir)
        try index.update()
        #expect(try cost(store) == 10)
        #expect(try store.usage(since: .distantPast, by: .model).first?.requests == 1)
        #expect(try store.contextSeries(session: "claudeCode:s1").count == 1)

        // A subagent's file that is read later was in the total all along.
        try add(reply("a1", 1), dir.appendingPathComponent("p/-w-app/s1/subagents/agent-a.jsonl"))
        index.lookAgain()
        try index.update()
        #expect(try cost(store) == 10)

        // The session goes on, and closes a second time with one more request left out.
        try add(reply("m2", 5) + total(18, input: 4_000_000, output: 100_000), log)
        try index.update()
        #expect(try cost(store) == 18)

        // A price of one's own counts for these too: 4M in at $1, and 100k out at $10.
        try store.setPrice(Price(input: 1, write: 1, read: 1, output: 10), for: "claude-opus-5-6")
        #expect(try cost(store) == 5)
    }

    @Test func aTotalThatMayCoverSomethingElseIsLeftAlone() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let p = dir.path + "/p/"
        let call = "toolu_0123456789abcdef"
        func file(_ s: String) -> URL { URL(fileURLWithPath: p + s) }
        // A fork, whose total begins with its original's.
        try add(reply("m1", 1, tool: call), file("-w-app/s1.jsonl"))
        Thread.sleep(forTimeInterval: 0.02)
        try add(reply("m1", 1, tool: call) + reply("m2", 2) + total(8, input: 2_000_000), file("-w-app/fork.jsonl"))
        // After /clear: the total began with the session before it.
        try add(reply("c1", 21), file("-w-app/before.jsonl"))
        try add(reply("c2", 25) + total(8, input: 2_000_000, started: 20), file("-w-app/after.jsonl"))
        // A total that was started again has less than the log.
        try add(reply("r1", 41) + reply("r2", 42) + total(5, input: 1_000_000, output: 50_000, started: 41), file("-w-app/again.jsonl"))
        // Names that don't match would count everything twice.
        try add(reply("n1", 51) + total(4, input: 1_000_000, started: 51, model: "opus"), file("-w-app/name.jsonl"))
        let (store, index) = try setUp(dir)
        try index.update()
        #expect(try cost(store, "fork") == 4 && cost(store, "after") == 4 && cost(store, "again") == 8 && cost(store, "name") == 4)
        #expect(try store.totals(since: .distantPast).cost == 28)
    }

    @Test func aRequestUnderWayWhenATotalWasSavedCountsOnce() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        // The first total already has m2, which is in the log five minutes later. The second misses nothing.
        try add(
            reply("m1", 1) + total(8, input: 2_000_000) + reply("m2", 6) + total(8, input: 2_000_000),
            dir.appendingPathComponent("p/-w-app/s1.jsonl"))
        let (store, index) = try setUp(dir)
        try index.update()
        #expect(try cost(store) == 8)
    }

    @Test func totalsInFilesReadBeforeAreFound() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        try add(reply("m1", 1) + total(10, input: 2_000_000, output: 100_000), dir.appendingPathComponent("p/-w-app/s1.jsonl"))
        let (store, index) = try setUp(dir)
        try index.update()
        // As an older version left it.
        try store.pool.write {
            try $0.execute(sql: "DELETE FROM totals; DELETE FROM usage WHERE agent = 'unlogged'; INSERT INTO again SELECT path FROM files")
        }
        #expect(try cost(store) == 4)
        let next = Indexer(store: store, adapters: [ClaudeAdapter(root: dir.path + "/p")])
        #expect(try next.update().changed)
        #expect(try cost(store) == 10)
        #expect(try store.pool.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM again") } == 0)
    }

    @Test func closingTheAppWhileItReadsDoesNotCountTwice() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        try add(reply("m1", 1) + total(8, input: 2_000_000), dir.appendingPathComponent("p/-w-app/s1.jsonl"))
        Thread.sleep(forTimeInterval: 0.02)
        try add(reply("a1", 1), dir.appendingPathComponent("p/-w-app/s1/subagents/agent-a.jsonl"))
        let (store, index) = try setUp(dir)
        try index.update()
        // As it is left when the app ends after the subagent's file was saved, and before the total was compared again.
        try store.pool.write {
            try $0.execute(
                sql:
                    "UPDATE usage SET input = 1000000, cost = 4, listed = 4 WHERE agent = 'unlogged'; INSERT INTO usage SELECT client, 'x', session, 'unlogged', path, ts, model, 1000000, 0, 0, 0, 0, 4, 4, 0, '', '' FROM usage WHERE agent = ''"
            )
        }
        #expect(try cost(store) == 12)
        try Indexer(store: store, adapters: [ClaudeAdapter(root: dir.path + "/p")]).update()
        #expect(try cost(store) == 8)
    }

    @Test func anEarlierSessionFoundLaterIsNotCountedTwice() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        try add(reply("c2", 25) + total(8, input: 2_000_000, started: 20), dir.appendingPathComponent("p/-w-app/after.jsonl"))
        let (store, index) = try setUp(dir)
        try index.update()
        try add(reply("c1", 21), dir.appendingPathComponent("p/-w-app/before.jsonl"))
        index.lookAgain()
        try index.update()
        #expect(try cost(store, "after") == 4 && store.totals(since: .distantPast).cost == 8)
    }

    @Test func driversOfCost() throws {
        let dir = try folder()
        let log = dir.appendingPathComponent("p/-w-app/s1.jsonl")
        defer { try? FileManager.default.removeItem(at: dir) }
        let (store, index) = try setUp(dir)
        #expect(try store.costDrivers(since: .distantPast).isEmpty)
        // $0.40; $0.08 with a long context; $0.50 to save it again nine minutes later. The total has $1 more.
        try add(reply("m1", 1, input: 100_000) + reply("m2", 2, input: 0, read: 400_000) + reply("m3", 11, input: 0, write: 100_000), log)
        try add(total(1.98, input: 350_000), log)
        try index.update()
        let d = try store.costDrivers(since: .distantPast)
        #expect(d.map(\.kind) == [.breaks, .context])
        #expect(abs(d[0].cost - 0.5) < 1e-9 && abs(d[1].cost - 0.08) < 1e-9 && abs(d[0].share - 0.5 / 0.98) < 1e-9)
        #expect(try Reports(store: store, includesText: false).run("drivers", ["days": 3650]).rows.count == 2)
    }

    @Test func openAIPrices() throws {
        func cost(_ m: String, input: Int = 0, write: Int = 0, read: Int = 0, output: Int = 0) -> Double? {
            Pricing.cost(model: m, input: input, write5m: write, write1h: 0, read: read, output: output)
        }
        #expect(cost("gpt-6.2-sol", input: 100_000, write: 100_000, output: 100_000) == 1.45)
        // Up to 272,000 tokens it is the usual price; above that, twice as much for all input and half as much again for output.
        #expect(cost("gpt-6.2-sol", input: 272_000) == 0.544 && cost("gpt-6.2-sol", input: 200_000, read: 100_000, output: 100_000) == 2.32)
        #expect(cost("gpt-5.3-codex", input: 1_000_000) == 1.75)
        #expect(cost("openai/gpt-5.4-2026-03-05", input: 100_000) == 0.25 && cost("gpt-5.4-mini", input: 100_000) == 0.075)
        // Many requests added up say nothing about how long one of them was.
        #expect(Pricing.cost(model: "gpt-6.2-sol", input: 1_000_000, write5m: 0, write1h: 0, read: 0, output: 0, summed: true) == 2)
        // Not on the price list, so not guessed from a name like it.
        #expect(cost("gpt-5.2-codex", input: 1) == nil && cost("gpt-oss-120b", input: 1) == nil && cost("gpt-6.2-sol-new", input: 1) == nil)
    }

    @Test func aCodexSessionWithPlanLimitsIsOnThePlan() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        func session(_ id: String, _ limits: String) throws {
            try add(
                #"{"timestamp":"\#(time(1))","type":"session_meta","payload":{"cwd":"/w/app"}}"# + "\n"
                    + #"{"timestamp":"\#(time(1))","type":"turn_context","payload":{"model":"gpt-6.2-sol"}}"# + "\n"
                    + #"{"timestamp":"\#(time(2))","type":"event_msg","payload":{"type":"token_count","info":{"last_token_usage":{"input_tokens":200000,"output_tokens":0,"total_tokens":200000},"total_token_usage":{"total_tokens":200000}},"rate_limits":\#(limits)}}"#
                    + "\n",
                dir.appendingPathComponent("c/2026/12/25/rollout-2026-12-25T10-00-00-\(id).jsonl"))
        }
        try session(
            "00000000-0000-0000-0000-000000000001", #"{"primary":{"used_percent":12.0,"window_minutes":300,"resets_at":1800000100}}"#)
        try session("00000000-0000-0000-0000-000000000002", "null")
        let store = try Store(url: dir.appendingPathComponent("db/h.sqlite"))
        try Indexer(store: store, adapters: [CodexAdapter(root: dir.path + "/c")]).update()
        func split() throws -> [Double] {
            let b = try store.billing(since: .distantPast, planSince: nil)
            return [b.subscription, b.api, b.unknown]
        }
        #expect(try split() == [0.4, 0, 0.4])
        try store.pool.write { try $0.execute(sql: "DELETE FROM billing; INSERT INTO again SELECT path FROM files") }
        _ = try Again.look(store)
        #expect(try split() == [0.4, 0, 0.4])
    }
}
