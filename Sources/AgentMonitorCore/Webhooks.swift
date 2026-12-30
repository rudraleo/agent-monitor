import CryptoKit
import Foundation
import GRDB

/// A place outside this Mac that alerts are sent to. Its address is a secret, since
/// anyone who has it can post there, so it is kept in the Keychain and never here.
public struct Webhook: Codable, Identifiable, Hashable, Sendable {
    public enum Service: String, Codable, CaseIterable, Sendable, Identifiable {
        case slack, discord, teams, ntfy, other
        public var id: String { rawValue }
        public var name: String {
            switch self {
            case .slack: "Slack"
            case .discord: "Discord"
            case .teams: "Microsoft Teams"
            case .ntfy: "ntfy"
            case .other: "Other (JSON)"
            }
        }

        /// The service an address belongs to, or nil when it could be anything.
        public static func of(_ url: URL) -> Service? {
            let host = url.host()?.lowercased() ?? ""
            func under(_ d: String) -> Bool { host == d || host.hasSuffix("." + d) }
            if host == "hooks.slack.com" || host == "hooks.slack-gov.com" { return .slack }
            if (under("discord.com") || under("discordapp.com")) && url.path().hasPrefix("/api/") { return .discord }
            if under("webhook.office.com") || under("logic.azure.com") || under("powerplatform.com") { return .teams }
            return host == "ntfy.sh" ? .ntfy : nil
        }
    }

    public var id = UUID()
    public var name = ""
    public var service = Service.slack
    public var kinds: Set<AlertKind> = [.needsYou, .stuck, .failures, .cost]
    /// Session names are often the first words of a prompt, so they are left out unless asked for.
    public var includesNames = false
    public var isOn = true
    /// Whether messages are signed. Optional so that webhooks saved before this existed still load.
    public var signs: Bool?
    public init() {}

    /// Checks what someone typed. Only this Mac itself may be reached without encryption.
    public static func address(_ text: String) throws -> URL {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // The address is later passed to the Keychain tool in quotes, on one line.
        guard !t.isEmpty, t.count <= 2000, t.utf8.allSatisfy({ $0 > 32 && $0 < 127 && $0 != 34 && $0 != 92 }),
            let u = URL(string: t), u.absoluteString == t, let host = u.host(), !host.isEmpty
        else { throw ToolError("That isn't a complete web address.") }
        let local = ["localhost", "127.0.0.1"].contains(host)
        guard u.scheme?.lowercased() == "https" || (local && u.scheme?.lowercased() == "http") else {
            throw ToolError("The address must start with https://.")
        }
        return u
    }
}

/// What is sent. It never holds a prompt, a reply, a command or a file name.
public struct WebhookMessage: Equatable, Sendable {
    public var kind: AlertKind?
    public var title: String
    public var body: String
    public var agent: String?
    public var time: Date

    public init(_ a: FiredAlert, includesNames: Bool) {
        kind = a.kind
        time = a.ts
        let client = a.session.flatMap { AgentClient(rawValue: String($0.prefix { $0 != ":" })) }
        agent = client?.name
        // Without a session the title holds only an application's name or an amount.
        if a.session == nil {
            title = a.title
            // Except a budget's, which can name a project.
            if a.kind == .budget, !includesNames, let m = title.firstMatch(of: #/ budget for (.+) (is used up|may run out)$/#),
                !AgentClient.allCases.contains(where: { $0.name == m.1 })
            {
                title.replaceSubrange(m.range, with: " budget for a project \(m.2)")
            }
        } else if !includesNames {
            title = AlertEngine.headline(a.kind, agent ?? "An agent")
        } else {
            title = a.kind == .needsYou ? AlertEngine.headline(.needsYou, a.title) : a.title
        }
        title = String(title.split(whereSeparator: \.isNewline).joined(separator: " ").prefix(200))
        // This alert's own text quotes the command the agent wants to run.
        body = a.kind == .needsYou ? "It is waiting for a permission or an answer." : a.body
        // These name a command, a file, a folder or another session.
        if a.kind == .loop { body = "It keeps making the same call, or editing the same file, while calls fail." }
        if a.kind == .risky { body = "\(a.body.prefix { $0 != ":" }). Open Agent Monitor to see the call." }
        // The second line names projects.
        if a.kind == .weekly, !includesNames { body = String(a.body.prefix { $0 != "\n" }) }
        if a.kind == .clash {
            if !includesNames { title = "Two agents are working in the same folder" }
            body = "Each can overwrite the other's changes."
        }
    }

    public init(testAt time: Date = .now) {
        self.time = time
        title = "Agent Monitor is connected"
        body = "Alerts you chose will appear here."
    }

    public func request(_ service: Webhook.Service, _ address: URL) throws -> URLRequest {
        var url = address
        let json: [String: Any]
        switch service {
        case .slack:
            func safe(_ s: String) -> String {
                s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(
                    of: ">", with: "&gt;")
            }
            json = ["text": "*\(safe(title))*\n\(safe(body))"]
        case .discord:
            json = ["content": "**\(title)**\n\(body)", "allowed_mentions": ["parse": [String]()]]
        case .teams:
            let blocks: [[String: Any]] = [
                ["type": "TextBlock", "text": title, "weight": "Bolder", "size": "Medium", "wrap": true],
                ["type": "TextBlock", "text": body, "wrap": true],
            ]
            let card: [String: Any] = [
                "$schema": "http://adaptivecards.io/schemas/adaptive-card.json", "type": "AdaptiveCard", "version": "1.2", "body": blocks,
            ]
            json = [
                "type": "message",
                "attachments": [["contentType": "application/vnd.microsoft.card.adaptive", "content": card] as [String: Any]],
            ]
        case .ntfy:
            // JSON goes to the server's root, with the topic inside it.
            let topic = address.lastPathComponent
            guard !topic.isEmpty, topic != "/" else {
                throw ToolError("Add your topic to the end of the address, like https://ntfy.sh/your-topic.")
            }
            url = address.deletingLastPathComponent()
            json = ["topic": topic, "title": title, "message": body, "priority": kind == .needsYou ? 4 : 3]
        case .other:
            var o = [
                "event": kind?.rawValue ?? "test", "title": title, "message": body, "text": "\(title)\n\(body)",
                "time": time.formatted(.iso8601),
            ]
            o["agent"] = agent
            json = o
        }
        var r = URLRequest(url: url, timeoutInterval: 15)
        r.httpMethod = "POST"
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.setValue("AgentMonitor", forHTTPHeaderField: "User-Agent")
        r.httpBody = try JSONSerialization.data(withJSONObject: json, options: [.sortedKeys, .withoutEscapingSlashes])
        return r
    }
}

public struct WebhookSender: Sendable {
    /// Seconds to wait before each further attempt.
    var waits: [Double]
    public init(waits: [Double] = [5, 30]) { self.waits = waits }

    /// Following a redirect would hand the message to an address nobody chose.
    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ s: URLSession, task: URLSessionTask, willPerformHTTPRedirection r: HTTPURLResponse, newRequest: URLRequest) async
            -> URLRequest?
        { nil }
    }
    private static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.httpShouldSetCookies = false
        c.urlCache = nil
        return URLSession(configuration: c)
    }()

    /// Lets the receiver check that a message came from here and is recent: the signature is
    /// HMAC-SHA256 over the timestamp, a full stop and the body.
    static func sign(_ r: inout URLRequest, with secret: String, at now: Date) {
        let time = String(Int(now.timeIntervalSince1970))
        let mac = HMAC<SHA256>.authenticationCode(
            for: Data((time + ".").utf8) + (r.httpBody ?? Data()), using: SymmetricKey(data: Data(secret.utf8)))
        r.setValue(time, forHTTPHeaderField: "X-Agent-Monitor-Timestamp")
        r.setValue("sha256=" + mac.map { String(format: "%02x", $0) }.joined(), forHTTPHeaderField: "X-Agent-Monitor-Signature")
    }
    public static func newSecret() -> String {
        SymmetricKey(size: .bits256).withUnsafeBytes { $0.map { String(format: "%02x", $0) }.joined() }
    }

    /// `onAttempt` is told the number of each try as it starts.
    public func send(
        _ m: WebhookMessage, to address: URL, as service: Webhook.Service, secret: String? = nil, onAttempt: (Int) -> Void = { _ in }
    ) async throws {
        var request = try m.request(service, address)
        var tries = 0
        var left = waits[...]
        while true {
            let problem: ToolError
            tries += 1
            onAttempt(tries)
            if let secret { Self.sign(&request, with: secret, at: .now) }
            var wait = left.first
            do {
                let (_, response) = try await Self.session.data(for: request, delegate: NoRedirects())
                let http = response as? HTTPURLResponse
                let code = http?.statusCode ?? 0
                switch code {
                case 200..<300: return
                case 300..<400: throw ToolError("The address sends visitors somewhere else, so nothing was sent. Use the final address.")
                case 401, 403, 404, 410:
                    throw ToolError(
                        "The service no longer accepts this address (error \(code)). Create a new webhook there and paste its address.")
                case 408, 429, 500...:
                    problem = ToolError(
                        code == 429 ? "The service is limiting how many messages it accepts." : "The service had a problem (error \(code))."
                    )
                    if let s = http?.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init), let w = wait {
                        wait = min(max(s, w), 60)
                    }
                default: throw ToolError("The service refused the message (error \(code)). Check that the format matches the service.")
                }
            } catch let e as URLError {
                if e.code == .cancelled { throw CancellationError() }
                problem = ToolError(e.localizedDescription)
            }
            guard let wait else { throw problem }
            left = left.dropFirst()
            try await Task.sleep(for: .seconds(wait))
        }
    }
}

/// Keeps webhook addresses in the login Keychain through Apple's own tool. This app is
/// signed anew by every build, and macOS would ask for a password after each update if
/// the app owned the items. The cost is that other programs run by the same user can
/// read them through that tool too.
public struct WebhookSecrets: Sendable {
    let service: String
    public init(service: String = "Agent Monitor webhook") { self.service = service }

    public func save(_ address: URL, for id: UUID) throws {
        try save(Webhook.address(address.absoluteString).absoluteString, account: id.uuidString)
    }
    public func save(signing secret: String, for id: UUID) throws {
        guard secret.isWhole("[0-9a-f]{64}") else { throw ToolError("The signing key is not valid.") }
        try save(secret, account: id.uuidString + "-signing")
    }
    public func signing(_ id: UUID) throws -> String {
        guard let s = try value(id.uuidString + "-signing") else {
            throw ToolError("Its signing key could not be read from your Keychain. Turn signing off and on again to make a new one.")
        }
        return s
    }

    private func save(_ a: String, account: String) throws {
        // Sent on standard input, because other programs can see a command's arguments.
        let line = "add-generic-password -U -s \"\(service)\" -a \(account) -w \"\(a)\"\n"
        _ = try Program.run("/usr/bin/security", ["-i"], home: AgentMonitorCore.home, stdin: Data(line.utf8), timeout: 60)
        // The tool reports success for the session even when a line in it failed.
        guard try value(account) == a else { throw ToolError("It could not be saved in your Keychain.") }
    }

    public func read(_ id: UUID) throws -> URL {
        guard let v = try value(id.uuidString), let u = try? Webhook.address(v) else {
            throw ToolError("Its address could not be read from your Keychain. Edit the webhook and paste the address again.")
        }
        return u
    }
    private func value(_ account: String) throws -> String? {
        let r = try Program.run(
            "/usr/bin/security", ["find-generic-password", "-s", service, "-a", account, "-w"], home: AgentMonitorCore.home, timeout: 60)
        return r.status == 0 ? String(decoding: r.out, as: UTF8.self).trimmingCharacters(in: .newlines) : nil
    }

    public func delete(_ id: UUID) throws {
        try delete(account: id.uuidString)
        try delete(account: id.uuidString + "-signing")
    }
    private func delete(account: String) throws {
        let r = try Program.run(
            "/usr/bin/security", ["delete-generic-password", "-s", service, "-a", account], home: AgentMonitorCore.home, timeout: 60)
        // 44 means there was nothing to delete.
        guard r.status == 0 || r.status == 44 else { throw ToolError("Its address could not be removed from your Keychain.") }
    }
}

/// One message that was sent, or could not be.
public struct Delivery: Identifiable, Sendable, Hashable {
    public var id: Int64
    public var at: Date
    public var webhook: UUID
    public var title: String
    public var attempts: Int
    public var problem: String?
}

extension Store {
    /// Keeps the last thousand.
    public func record(delivery title: String, to webhook: UUID, attempts: Int, problem: String?, at: Date = .now) throws {
        try pool.write {
            try $0.execute(
                sql: "INSERT INTO deliveries(ts, webhook, title, attempts, problem) VALUES (?,?,?,?,?)",
                arguments: [at.timeIntervalSince1970, webhook.uuidString, title, attempts, problem])
            try $0.execute(sql: "DELETE FROM deliveries WHERE id <= (SELECT MAX(id) FROM deliveries) - 1000")
        }
    }
    public func deliveries(limit: Int = 100) throws -> [Delivery] {
        try pool.read {
            try Row.fetchAll($0, sql: "SELECT * FROM deliveries ORDER BY id DESC LIMIT ?", arguments: [limit]).compactMap { r in
                UUID(uuidString: r["webhook"]).map {
                    Delivery(
                        id: r["id"], at: Date(timeIntervalSince1970: r["ts"]), webhook: $0, title: r["title"], attempts: r["attempts"],
                        problem: r["problem"])
                }
            }
        }
    }
}
