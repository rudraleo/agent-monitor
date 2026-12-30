import Foundation
import Testing

@testable import AgentMonitorCore

/// A real web server on this Mac that answers with the given codes in turn and keeps what it was sent.
private final class StandIn {
    let url: URL
    private let process = Process(), log: URL
    init(_ codes: [Int]) throws {
        log = FileManager.default.temporaryDirectory.appendingPathComponent("agentmon-hook-\(UUID())")
        FileManager.default.createFile(atPath: log.path, contents: nil)
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments =
            [
                "-I", "-c",
                """
                import sys, http.server
                codes = [int(c) for c in sys.argv[2:]]
                class H(http.server.BaseHTTPRequestHandler):
                    def do_POST(s):
                        body = s.rfile.read(int(s.headers['Content-Length'])).decode()
                        open(sys.argv[1], 'a').write(s.path + ' ' + body + '\\n')
                        c = codes.pop(0) if len(codes) > 1 else codes[0]
                        s.send_response(c)
                        if c == 302: s.send_header('Location', '/elsewhere')
                        if c == 429: s.send_header('Retry-After', '0')
                        s.send_header('Content-Length', '0'); s.end_headers()
                    do_GET = lambda s: (open(sys.argv[1], 'a').write('GET\\n'), s.send_response(200), s.end_headers())
                    def log_message(s, *a): pass
                h = http.server.HTTPServer(('127.0.0.1', 0), H)
                print(h.server_port, flush=True)
                h.serve_forever()
                """, log.path,
            ] + codes.map(String.init)
        let out = Pipe()
        process.standardOutput = out
        try process.run()
        let port = String(decoding: out.fileHandleForReading.availableData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        url = try Webhook.address("http://127.0.0.1:\(port)/hook")
    }
    var received: [String] { ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init) }
    deinit {
        process.terminate()
        try? FileManager.default.removeItem(at: log)
    }
}

@Suite struct WebhookTests {
    private let asked = FiredAlert(
        ts: Date(timeIntervalSince1970: 0), kind: .needsYou, key: "k", session: "claudeCode:s", title: "Secret plan",
        body: "Claude needs permission\nBash: rm secret.txt")

    private func body(_ m: WebhookMessage, _ s: Webhook.Service, _ u: String = "https://x.co/a") throws -> NSDictionary {
        try #require(try JSONSerialization.jsonObject(with: data(m, s, u)) as? NSDictionary)
    }
    private func data(_ m: WebhookMessage, _ s: Webhook.Service, _ u: String = "https://x.co/a") throws -> Data {
        try m.request(s, URL(string: u)!).httpBody ?? Data()
    }

    @Test func commandsAreNeverSentAndNamesOnlyWhenAsked() throws {
        for s in Webhook.Service.allCases {
            let hidden = String(decoding: try data(WebhookMessage(asked, includesNames: false), s), as: UTF8.self)
            #expect(!hidden.localizedCaseInsensitiveContains("secret") && hidden.contains("Claude Code needs you"))
            let named = String(decoding: try data(WebhookMessage(asked, includesNames: true), s), as: UTF8.self)
            #expect(named.contains("Secret plan needs you") && !named.contains("secret.txt"))
        }
        // No kind of alert lets the name through in its body either.
        for k in AlertKind.allCases {
            let m = WebhookMessage(AlertEngine.example(k, settings: AlertSettings()), includesNames: false)
            #expect(!(m.title + m.body).contains("login") && !m.title.isEmpty && !m.body.isEmpty)
            #expect(!WebhookMessage(AlertEngine.example(k, settings: AlertSettings()), includesNames: true).body.contains("npm"))
        }
        let cost = WebhookMessage(AlertEngine.example(.cost, settings: AlertSettings()), includesNames: false)
        #expect(cost.title == "API charges have reached $200 today")
    }

    @Test func eachServiceGetsItsOwnFormat() throws {
        var a = asked
        a.title = "<!channel> A&B\n@everyone"
        let m = WebhookMessage(a, includesNames: true)
        #expect(
            try body(m, .slack) == ["text": "*&lt;!channel&gt; A&amp;B @everyone needs you*\nIt is waiting for a permission or an answer."])
        #expect(try body(m, .discord)["allowed_mentions"] as? NSDictionary == ["parse": []])
        let cards = try body(m, .teams)["attachments"] as? [NSDictionary]
        let card = try #require(cards?.first)
        #expect(card["contentType"] as? String == "application/vnd.microsoft.card.adaptive")
        #expect(((card["content"] as? NSDictionary)?["body"] as? [NSDictionary])?.first?["text"] as? String == m.title)
        #expect(try body(m, .ntfy, "https://ntfy.sh/my-topic")["topic"] as? String == "my-topic")
        #expect(try m.request(.ntfy, URL(string: "https://ntfy.sh/my-topic")!).url?.absoluteString == "https://ntfy.sh/")
        #expect(throws: ToolError.self) { try m.request(.ntfy, URL(string: "https://ntfy.sh/")!) }
        let other = try body(m, .other)
        #expect(
            other["event"] as? String == "needsYou" && other["agent"] as? String == "Claude Code"
                && other["time"] as? String == "1970-01-01T00:00:00Z")
    }

    @Test func addressesAreChecked() throws {
        for bad in [
            "", "hello", "http://example.com/x", "file:///etc/passwd", "https://", "https://x.co/a b", "https://x.co/\"q",
            "https://x.co/a\\b", "https://x.co/a\nadd", "http://127.0.0.1.evil.co/", "https://x.co/" + String(repeating: "a", count: 2000),
        ] {
            #expect(throws: ToolError.self, "\(bad.prefix(40))") { try Webhook.address(bad) }
        }
        let kinds: [(String, Webhook.Service?)] = [
            ("https://hooks.slack.com/services/T/B/x", .slack), ("https://discord.com/api/webhooks/1/x", .discord),
            ("https://discord.com/channels/1", nil),
            ("https://prod-1.westus.logic.azure.com:443/workflows/x?sig=y", .teams), ("https://ntfy.sh/t", .ntfy),
            ("https://hooks.slack.com.evil.co/", nil), ("http://localhost:8080/x", nil),
        ]
        for (a, s) in kinds { #expect(Webhook.Service.of(try Webhook.address(" \(a)\n")) == s, "\(a)") }
    }

    @Test func busyServicesAreTriedAgainAndRefusalsAreNot() async throws {
        let m = WebhookMessage(testAt: .now)
        let sender = WebhookSender(waits: [0.05, 0.05])
        let recovers = try StandIn([503, 429, 204])
        try await sender.send(m, to: recovers.url, as: .slack)
        #expect(recovers.received.count == 3 && Set(recovers.received).count == 1)
        let down = try StandIn([500])
        await #expect(throws: ToolError("The service had a problem (error 500).")) { try await sender.send(m, to: down.url, as: .slack) }
        #expect(down.received.count == 3)
        for code in [400, 404, 302] {
            let s = try StandIn([code])
            await #expect(throws: ToolError.self) { try await sender.send(m, to: s.url, as: .slack) }
            #expect(s.received.count == 1, "\(code): tried once, and a redirect is not followed")
        }
        // Nothing listens on port 1; the message must not repeat the address.
        do {
            try await WebhookSender(waits: []).send(m, to: URL(string: "http://127.0.0.1:1/token")!, as: .slack)
            Issue.record("sent")
        } catch { #expect(!error.localizedDescription.contains("token")) }
    }

    /// Uses the real login Keychain under a name of its own, and removes what it adds.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTMON_LIVE"] != nil))
    func addressesSurviveInTheKeychain() throws {
        let s = WebhookSecrets(service: "Agent Monitor test \(UUID())")
        let id = UUID()
        defer { try? s.delete(id) }
        for a in ["https://x.co/a?b='c'&d=$(e)#g;h%20", "https://x.co/" + String(repeating: "z", count: 1980)] {
            let u = try Webhook.address(a)
            try s.save(u, for: id)
            #expect(try s.read(id) == u)
        }
        try s.delete(id)
        #expect(throws: ToolError.self) { try s.read(id) }
        try s.delete(id)
    }

    @Test func savedSettingsNeverHoldTheAddress() throws {
        let w = Webhook()
        let d = try JSONEncoder().encode(w)
        #expect(try JSONDecoder().decode(Webhook.self, from: d) == w)
        let keys = try #require(try JSONSerialization.jsonObject(with: d) as? NSDictionary).allKeys.compactMap { $0 as? String }
        #expect(Set(keys) == ["id", "name", "service", "kinds", "includesNames", "isOn"])
    }
}
