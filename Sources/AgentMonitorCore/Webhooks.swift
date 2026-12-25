import Foundation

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
    public init() {}

    /// Checks what someone typed. Only this Mac itself may be reached without encryption.
    public static func address(_ text: String) throws -> URL {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // The address is later passed to the Keychain tool in quotes, on one line.
        guard !t.isEmpty, t.count <= 2000, t.utf8.allSatisfy({ $0 > 32 && $0 < 127 && $0 != 34 && $0 != 92 }),
            let u = URL(string: t), u.absoluteString == t, let host = u.host(), !host.isEmpty
        else { throw ToolError("That isn't a complete web address.") }
        let local = ["localhost", "127.0.0.1"].contains(host)
        guard u.scheme?.lowercased() == "https" || (local && u.scheme?.lowercased() == "http") else { throw ToolError("The address must start with https://.") }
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
        if a.session == nil { title = a.title }
        else if !includesNames { title = AlertEngine.headline(a.kind, agent ?? "An agent") }
        else { title = a.kind == .needsYou ? AlertEngine.headline(.needsYou, a.title) : a.title }
        title = String(title.split(whereSeparator: \.isNewline).joined(separator: " ").prefix(200))
        // This alert's own text quotes the command the agent wants to run.
        body = a.kind == .needsYou ? "It is waiting for a permission or an answer." : a.body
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
                s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
            }
            json = ["text": "*\(safe(title))*\n\(safe(body))"]
        case .discord:
            json = ["content": "**\(title)**\n\(body)", "allowed_mentions": ["parse": [String]()]]
        case .teams:
            let blocks: [[String: Any]] = [
                ["type": "TextBlock", "text": title, "weight": "Bolder", "size": "Medium", "wrap": true],
                ["type": "TextBlock", "text": body, "wrap": true],
            ]
            let card: [String: Any] = ["$schema": "http://adaptivecards.io/schemas/adaptive-card.json", "type": "AdaptiveCard", "version": "1.2", "body": blocks]
            json = ["type": "message", "attachments": [["contentType": "application/vnd.microsoft.card.adaptive", "content": card] as [String: Any]]]
        case .ntfy:
            // JSON goes to the server's root, with the topic inside it.
            let topic = address.lastPathComponent
            guard !topic.isEmpty, topic != "/" else { throw ToolError("Add your topic to the end of the address, like https://ntfy.sh/your-topic.") }
            url = address.deletingLastPathComponent()
            json = ["topic": topic, "title": title, "message": body, "priority": kind == .needsYou ? 4 : 3]
        case .other:
            var o = ["event": kind?.rawValue ?? "test", "title": title, "message": body, "text": "\(title)\n\(body)", "time": time.formatted(.iso8601)]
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
        func urlSession(_ s: URLSession, task: URLSessionTask, willPerformHTTPRedirection r: HTTPURLResponse, newRequest: URLRequest) async -> URLRequest? { nil }
    }
    private static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.httpShouldSetCookies = false
        c.urlCache = nil
        return URLSession(configuration: c)
    }()

    public func send(_ m: WebhookMessage, to address: URL, as service: Webhook.Service) async throws {
        let request = try m.request(service, address)
        var left = waits[...]
        while true {
            let problem: ToolError
            var wait = left.first
            do {
                let (_, response) = try await Self.session.data(for: request, delegate: NoRedirects())
                let http = response as? HTTPURLResponse, code = http?.statusCode ?? 0
                switch code {
                case 200..<300: return
                case 300..<400: throw ToolError("The address sends visitors somewhere else, so nothing was sent. Use the final address.")
                case 401, 403, 404, 410: throw ToolError("The service no longer accepts this address (error \(code)). Create a new webhook there and paste its address.")
                case 408, 429, 500...:
                    problem = ToolError(code == 429 ? "The service is limiting how many messages it accepts." : "The service had a problem (error \(code)).")
                    if let s = http?.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init), let w = wait { wait = min(max(s, w), 60) }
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
        let a = try Webhook.address(address.absoluteString).absoluteString
        // Sent on standard input, because other programs can see a command's arguments.
        let line = "add-generic-password -U -s \"\(service)\" -a \(id.uuidString) -w \"\(a)\"\n"
        _ = try Program.run("/usr/bin/security", ["-i"], home: AgentMonitorCore.home, stdin: Data(line.utf8), timeout: 60)
        // The tool reports success for the session even when a line in it failed.
        guard try read(id) == address else { throw ToolError("The address could not be saved in your Keychain.") }
    }

    public func read(_ id: UUID) throws -> URL {
        let r = try Program.run("/usr/bin/security", ["find-generic-password", "-s", service, "-a", id.uuidString, "-w"], home: AgentMonitorCore.home, timeout: 60)
        guard r.status == 0, let u = try? Webhook.address(String(decoding: r.out, as: UTF8.self)) else {
            throw ToolError("Its address could not be read from your Keychain. Edit the webhook and paste the address again.")
        }
        return u
    }

    public func delete(_ id: UUID) throws {
        let r = try Program.run("/usr/bin/security", ["delete-generic-password", "-s", service, "-a", id.uuidString], home: AgentMonitorCore.home, timeout: 60)
        // 44 means there was nothing to delete.
        guard r.status == 0 || r.status == 44 else { throw ToolError("Its address could not be removed from your Keychain.") }
    }
}
