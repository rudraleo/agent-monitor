import Foundation
import Testing

@testable import AgentMonitorCore

@Suite struct SecretTests {
    @Test func secretsAreHiddenAndOrdinaryTextIsNot() {
        // Put together here, so that no scanner takes this file for one that holds keys.
        let a = "sk-" + "ant-api03-" + String(repeating: "aB3", count: 12)
        let g = "gh" + "p_" + String(repeating: "x1", count: 18)
        let w = "AKIA" + "ABCDEFGH12345678"
        for s in [
            "key \(a) end", "https://\(g)@github.com", "id \(w)", "postgres://bob:hunter2@db/x",
            #"{"api_key": "\#(String(repeating: "q9", count: 12))"}"#,
            "Authorization: Bearer \(String(repeating: "Zz0", count: 10))",
            "-----BEGIN RSA " + "PRIVATE KEY-----\nMIIabc\n-----END RSA " + "PRIVATE KEY-----",
        ] {
            let m = Redact.text(s)
            #expect(
                m.contains("•••") && !m.contains("hunter2") && !m.contains("MIIabc") && !m.contains("aB3aB3") && !m.contains("q9q9")
                    && !m.contains("Zz0Zz0"), "\(s)")
        }
        for s in [
            "let token = lexer.next()", "max_tokens: 200000", "https://example.com:8080/a@b",
            "commit eb0ea09d76e279cbeb21a195d6c41f357bc00000", "task-force-of-long-kebab-case-names-2", "password: ask the user",
        ] {
            #expect(Redact.text(s) == s)
        }
        // Whole before it is cut, so no first half of a key is left.
        #expect(!Writer.safe(String(repeating: "x ", count: 740) + a).contains("ant-api"))
        #expect(Writer.isClipped(Writer.safe(String(repeating: "x", count: 9000))))
    }

    @Test func copiesSavedBeforeAreCleaned() throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("am-old-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("c.sqlite")
        let a = try Archive(url: url)
        try a.save([.init(event: 1, ts: 1, input: "plain", output: nil)])
        #expect(try a.hideSecrets(limit: 10) == 0)
        try a.forgetSecrets()
        #expect(try a.hideSecrets(limit: 10) == 1 && a.hideSecrets(limit: 10) == 0)
        #expect(a.body(event: 1, ts: 1)?.input == "plain" && a.find("plain").count == 1)
        // Done once; not again the next time it is opened.
        #expect(try Archive(url: url).hideSecrets(limit: 10) == 0)
    }

    @Test func hidingIsQuick() {
        let s = String(repeating: #"let value = compute("some text", 42) // a line of code\n{"a-b-c-d":"e"}"#, count: 14_000)
        let t = Date()
        _ = Redact.text(s)
        #expect(Date().timeIntervalSince(t) < 3)
        // Long unbroken runs must not make it crawl.
        let u = Date()
        _ = Redact.text(String(repeating: "Ab3-", count: 100_000) + " token=" + String(repeating: "abcdefgh", count: 30_000))
        #expect(Date().timeIntervalSince(u) < 3)
    }
}

@Suite struct LoopTests {
    private func session(_ id: String, _ folder: String, _ status: SessionStatus = .working) -> SessionRow {
        var s = SessionRow(
            id: id, client: .claudeCode, nativeID: id, title: id, cwd: folder, model: "", branch: "", version: "", entrypoint: "",
            permissionMode: "", effort: "", started: .now, last: .now, lastActivity: .now, contextTokens: 0, contextWindow: 0,
            compactions: 0)
        s.status = status
        return s
    }

    @Test func onlySessionsWorkingInOneFolderClash() {
        #expect(
            Clash.pairs([session("a", "/w/x"), session("b", "/w/x/"), session("c", "/w/y")]).map { [$0.0.id, $0.1.id] } == [["a", "b"]])
        #expect(Clash.pairs([session("a", "/w/x"), session("b", "/w/x", .idle)]).isEmpty)
        #expect(Clash.pairs([session("a", ""), session("b", ""), session("c", home), session("d", home)]).isEmpty)
    }

    @Test func aLoopReplacesTheFailureAlert() {
        let s = AlertSettings()
        let one = [session("a", "/w")]
        func kinds(_ n: Int) -> [AlertKind] {
            var e = AlertEngine()
            return e.evaluate(
                AlertEngine.readings(
                    sessions: one, processes: [], costToday: BillingSplit(), settings: s, failures: ["a": 6],
                    loops: ["a": LoopSign(count: n, what: "make")]), settings: s
            ).map(\.kind)
        }
        #expect(kinds(4) == [.loop] && kinds(3) == [.failures])
        #expect(AlertEngine.example(.loop, settings: s).body.contains("npm test"))
    }
}
