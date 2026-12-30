import Foundation
import Testing

@testable import AgentMonitorCore

@Suite struct FormatTests {
    private final class Box {
        let dir = URL(fileURLWithPath: "/private/tmp/am-format-\(UUID().uuidString.prefix(8))"), store: Store, indexer: Indexer
        init() throws {
            store = try Store(url: dir.appendingPathComponent("db/h.sqlite"))
            indexer = Indexer(store: store, adapters: [ClaudeAdapter(root: dir.path + "/p")])
        }
        deinit { try? FileManager.default.removeItem(at: dir) }
        func write(_ session: String, _ lines: [String]) throws -> Indexer.Progress {
            let u = dir.appendingPathComponent("p/-w/\(session).jsonl")
            try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
            let old = FileManager.default.contents(atPath: u.path) ?? Data()
            try (old + Data((lines.joined(separator: "\n") + "\n").utf8)).write(to: u)
            return try indexer.update()
        }
        var notices: [FormatNotice] { get throws { try store.formatNotices(since: Date(timeIntervalSince1970: FormatTests.start - 10)) } }
    }
    static let start = 1_798_000_000.0
    private static func time(_ n: Int) -> String { Date(timeIntervalSince1970: start + Double(n)).ISO8601Format() }
    /// A step: a call with its token count, and its result.
    private static func step(
        _ s: String, _ n: Int, usage: String = #""usage":{"input_tokens":5,"output_tokens":7}"#, result: String = "tool_use_id"
    ) -> [String] {
        [
            #"{"type":"assistant","version":"9.1","timestamp":"\#(time(n * 2))","message":{"id":"\#(s)m\#(n)","model":"claude-opus-5-6",\#(usage),"content":[{"type":"tool_use","id":"\#(s)-call-\#(n)","name":"Bash","input":{"command":"ls"}}]}}"#,
            #"{"type":"user","timestamp":"\#(time(n * 2 + 1))","message":{"content":[{"type":"tool_result","\#(result)":"\#(s)-call-\#(n)","content":"ok"}]}}"#,
        ]
    }
    private static func prompt(_ n: Int) -> String { #"{"type":"user","timestamp":"\#(time(n * 2))","message":{"content":"Go on"}}"# }

    @Test func ordinaryFilesGiveNoNotice() throws {
        let b = try Box()
        // Ordinary files have long runs of records that hold nothing to show.
        let quiet = Array(repeating: #"{"type":"mode","mode":"normal"}"#, count: 100)
        let p = try b.write("a", [Self.prompt(0)] + (1...60).flatMap { Self.step("a", $0) } + quiet + [Self.prompt(70)] + quiet)
        #expect(try p.unread.isEmpty && b.notices.isEmpty)
    }

    @Test(arguments: [
        #""tokens":{"in":5,"out":7}"#, #""usage":{"prompt_tokens":5,"output_tokens":7}"#,
        #""usage":{"input_tokens":5,"completion_tokens":7}"#,
    ])
    func missingTokens(usage: String) throws {
        let b = try Box()
        // The agent was updated in the middle of a session.
        _ = try b.write(
            "a", [Self.prompt(0)] + (1...20).flatMap { Self.step("a", $0) } + (21...40).flatMap { Self.step("a", $0, usage: usage) })
        #expect(try b.notices.isEmpty)
        _ = try b.write("a", (41...55).flatMap { Self.step("a", $0, usage: usage) })
        let n = try #require(b.notices.first)
        #expect(n.client == .claudeCode && n.signs == [.tokens] && n.version == "9.1")
        // One that began earlier may still run the old version, so it changes nothing. A later one that is fine does.
        _ = try b.write("later", (100...105).flatMap { Self.step("later", $0) })
        #expect(try b.notices.isEmpty)
    }

    @Test func missingResults() throws {
        let b = try Box()
        _ = try b.write("a", (1...20).flatMap { Self.step("a", $0, result: "call_id") })
        // Until something is said after them, the calls could still be running.
        #expect(try b.notices.isEmpty)
        _ = try b.write("a", [Self.prompt(30)])
        #expect(try b.notices.map(\.signs) == [[.results]])
    }

    @Test func recordsThatGiveNothing() throws {
        let b = try Box()
        _ = try b.write("a", Self.step("a", 1))
        #expect(try b.write("a", Array(repeating: #"{"kind":"reply","text":"x"}"#, count: 149)).unread.isEmpty)
        #expect(try b.write("a", [#"{"kind":"reply","text":"x"}"#]).unread.map(\.signs) == [[.unread]])
        // It is remembered when the app is opened again, and gone once records can be read.
        let again = Indexer(store: b.store, adapters: [ClaudeAdapter(root: b.dir.path + "/p")])
        #expect(try again.update().unread.count == 1)
        #expect(try b.write("a", Self.step("a", 2)).unread.isEmpty)
        #expect(try b.write("b", Array(repeating: "not json", count: 15)).unread.count == 1)
    }

    @Test func oneNoticeForEachAgent() throws {
        let t = Date(timeIntervalSince1970: Self.start)
        let n = FormatNotice.merged([
            FormatNotice(client: .codex, signs: [.tokens], version: "1", at: t),
            FormatNotice(client: .codex, signs: [.unread], version: "2", at: t + 1),
            FormatNotice(client: .antigravity, signs: [.results], at: t),
        ])
        #expect(n.map(\.client) == [.antigravity, .codex] && n[1].signs == [.tokens, .unread] && n[1].version == "2")
        let link = n[1].report(appVersion: "0.3").absoluteString
        #expect(link.hasPrefix("https://github.com/rudraleo/agent-monitor/issues/new?title=") && link.contains("Codex%202"))
    }
}
