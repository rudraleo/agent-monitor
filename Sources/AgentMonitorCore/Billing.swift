import Foundation

/// Who pays for a session's usage. Agents do not record this per request, so it is
/// worked out from how the session is signed in, and saved while the session runs.
public enum Billing: String, Sendable {
    case subscription, api, unknown
}

public struct BillingSplit: Sendable, Equatable {
    public var subscription = 0.0
    /// The part of `subscription` that rests on the current account, not on a saved sign-in.
    public var assumed = 0.0
    public var api = 0.0
    public var unknown = 0.0
    public var total: Double { subscription + api + unknown }
    public init() {}
}

/// The plan Claude Code is signed in to. Only these fields are decoded from its account
/// file, which also holds personal details.
public struct ClaudeAccount: Sendable, Equatable {
    public var plan: String
    public var isSubscription: Bool
    public var since: Date?
    public var extraUsage: Bool

    private struct File: Decodable {
        struct Account: Decodable {
            var organizationType: String?
            var billingType: String?
            var subscriptionCreatedAt: String?
            var hasExtraUsageEnabled: Bool?
        }
        var oauthAccount: Account?
    }

    init?(json: Data) {
        guard let a = (try? JSONDecoder().decode(File.self, from: json))?.oauthAccount else { return nil }
        let type = a.organizationType ?? ""
        let names = [
            "claude_max": "Claude Max", "claude_pro": "Claude Pro", "claude_team": "Claude Team", "claude_enterprise": "Claude Enterprise",
            "claude_ultra": "Claude Ultra",
        ]
        isSubscription = names[type] != nil || (a.billingType ?? "").contains("subscription")
        plan = names[type] ?? (isSubscription ? "Claude subscription" : "Claude API account")
        since = a.subscriptionCreatedAt.flatMap(Parse.date).map(Date.init(timeIntervalSince1970:))
        extraUsage = a.hasExtraUsageEnabled ?? false
    }

    public static func current() -> ClaudeAccount? {
        FileManager.default.contents(atPath: home + "/.claude.json").flatMap(ClaudeAccount.init(json:))
    }

    /// Claude usage from here on is assumed to be on the plan when no sign-in was saved.
    public var assumedFrom: Date? { isSubscription ? since ?? .distantPast : nil }

    /// The current plan month, counted from the day the subscription began.
    public func monthStart(now: Date = Date(), calendar: Calendar = .current) -> Date? {
        guard isSubscription, let since, since <= now else { return nil }
        let months = calendar.dateComponents([.month], from: since, to: now).month ?? 0
        return calendar.date(byAdding: .month, value: months, to: since)
    }
}

enum SignIn {
    static let cloud: Set = ["CLAUDE_CODE_USE_BEDROCK", "CLAUDE_CODE_USE_VERTEX", "CLAUDE_CODE_USE_FOUNDRY"]
    static let names = cloud.union(["ANTHROPIC_AUTH_TOKEN", "ANTHROPIC_API_KEY", "CLAUDE_CODE_OAUTH_TOKEN"])

    /// Which sign-in variables a process was started with. Their values are secrets:
    /// they are only compared with "off" words here and never copied out.
    static func variables(inProcessArguments buf: [UInt8]) -> Set<String> {
        var found: Set<String> = []
        guard buf.count > 4 else { return found }
        let argc = buf.withUnsafeBytes { Int($0.loadUnaligned(as: Int32.self)) }
        var i = 4
        while i < buf.count, buf[i] != 0 { i += 1 }
        while i < buf.count, buf[i] == 0 { i += 1 }
        var index = 0
        while i < buf.count {
            let end = buf[i...].firstIndex(of: 0) ?? buf.count
            if index >= argc, let eq = buf[i..<end].firstIndex(of: UInt8(ascii: "=")), eq - i < 40 {
                let name = String(decoding: buf[i..<eq], as: UTF8.self)
                if names.contains(name), !isOff(buf[(eq + 1)..<end]) { found.insert(name) }
            }
            index += 1
            i = end + 1
        }
        return found
    }

    private static func isOff(_ value: ArraySlice<UInt8>) -> Bool {
        value.isEmpty || value.elementsEqual("0".utf8) || value.elementsEqual("false".utf8)
    }

    /// The same names, when set through a Claude Code settings file.
    static func variables(inSettings paths: [String]) -> Set<String> {
        var found: Set<String> = []
        for p in paths {
            guard let d = FileManager.default.contents(atPath: p), let o = (try? JSONSerialization.jsonObject(with: d)) as? JSON else {
                continue
            }
            if !o.str("apiKeyHelper").isEmpty { found.insert("apiKeyHelper") }
            for (k, v) in o.obj("env") where names.contains(k) && !["", "0", "false"].contains("\(v)") { found.insert(k) }
        }
        return found
    }

    /// Follows the order Claude Code itself uses (code.claude.com/docs/en/authentication).
    static func billing(_ v: Set<String>, account: ClaudeAccount?) -> Billing {
        if !v.isDisjoint(with: cloud) || v.contains("ANTHROPIC_AUTH_TOKEN") || v.contains("ANTHROPIC_API_KEY") || v.contains("apiKeyHelper")
        {
            return .api
        }
        if v.contains("CLAUDE_CODE_OAUTH_TOKEN") { return .subscription }
        return account.map { $0.isSubscription ? .subscription : .api } ?? .unknown
    }
}

/// Saves how each running Claude Code session is signed in.
public final class BillingWatcher: @unchecked Sendable {
    private var variables: [String: Set<String>] = [:]
    private var saved: [String: Billing] = [:]
    public init() {}

    /// Returns true when something new was saved.
    public func observe(sessions: [SessionRow], processes: [AgentProcess], account: ClaudeAccount?, store: Store, now: Date = Date())
        -> Bool
    {
        let roots = Dictionary(processes.filter { $0.pid == $0.root }.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
        var seen: Set<String> = []
        var changed = false
        for s in sessions where s.client == .claudeCode && !s.statusIsEstimated {
            guard let pid = s.pid, let p = roots[pid] else { continue }
            let key = "\(pid)-\(p.started.timeIntervalSince1970)"
            seen.insert(key)
            // A process's variables never change after it starts.
            let own = variables[key] ?? SignIn.variables(inProcessArguments: ProcessSampler.argumentBuffer(pid))
            variables[key] = own
            let settings = SignIn.variables(inSettings: [
                home + "/.claude/settings.json", s.cwd + "/.claude/settings.json", s.cwd + "/.claude/settings.local.json",
                "/Library/Application Support/ClaudeCode/managed-settings.json",
            ])
            let kind = SignIn.billing(own.union(settings), account: account)
            guard kind != .unknown, saved[s.id] != kind else { continue }
            if (try? store.saveBilling(session: s.id, kind: kind, processStarted: p.started, now: now)) == true { changed = true }
            saved[s.id] = kind
        }
        variables = variables.filter { seen.contains($0.key) }
        return changed
    }
}
