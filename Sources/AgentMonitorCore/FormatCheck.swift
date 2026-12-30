import Foundation
import GRDB

/// Signs that an agent now writes its files in a way this app can't fully read. Nothing fails when a field is renamed:
/// the figure is just missing, so what is missing has to be looked for.
public struct FormatNotice: Identifiable, Equatable, Sendable {
    public enum Sign: String, Sendable, CaseIterable { case unread, tokens, results }
    public var client: AgentClient
    public var signs: Set<Sign>
    /// The agent's own version, where it records one.
    public var version: String
    public var at: Date
    public init(client: AgentClient, signs: Set<Sign>, version: String = "", at: Date) {
        (self.client, self.signs, self.version, self.at) = (client, signs, version, at)
    }
    /// A new version of the agent, or something more that is missing, is a new notice.
    public var id: String { ([client.rawValue, version] + signs.map(\.rawValue).sorted()).joined(separator: " ") }
    public var title: String { "\(client.name)'s log format may have changed" }
    public var message: String {
        Sign.allCases.filter(signs.contains).map {
            switch $0 {
            case .unread: "Its newest records can't be understood, so recent activity may be missing."
            case .tokens: "Recent work has no complete token counts, so its tokens, cost and context may be too low or out of date."
            case .results: "Recent tool calls have no results, so they look unfinished and failures may be missing."
            }
        }.joined(separator: " ")
    }
    /// A new issue with nothing in it but the agent, its version, this app's version and what is missing.
    public func report(appVersion: String) -> URL {
        var c = URLComponents(string: "https://github.com/rudraleo/agent-monitor/issues/new")!
        let missing = Sign.allCases.filter(signs.contains).map(\.rawValue).joined(separator: ", ")
        c.queryItems = [
            URLQueryItem(name: "title", value: title),
            URLQueryItem(
                name: "body",
                value:
                    "Agent: \(client.name) \(version.isEmpty ? "(version not recorded)" : version)\nAgent Monitor: \(appVersion)\nMissing: \(missing)\n"
            ),
        ]
        return c.url!
    }

    /// One notice for each agent.
    public static func merged(_ all: [FormatNotice]) -> [FormatNotice] {
        Dictionary(grouping: all, by: \.client).values.map { same in
            let latest = same.max { $0.at < $1.at }!
            let version = same.filter { !$0.version.isEmpty }.max { $0.at < $1.at }?.version ?? ""
            return FormatNotice(
                client: latest.client, signs: same.reduce(into: []) { $0.formUnion($1.signs) }, version: version, at: latest.at)
        }.sorted { $0.client.name < $1.client.name }
    }
}

enum FormatCheck {
    /// Records in a row that gave nothing to store. In ordinary Claude Code files the most was 73.
    static let unread = 150
    /// Moments with a reply or a call since the last token count. In ordinary files the most was 11.
    static let steps = 30
    /// Moments with calls that never got a result, though the session went on.
    static let calls = 15
    /// These record tokens with each request.
    static let eachRequest: Set<AgentClient> = [.claudeCode, .codex, .antigravity, .geminiCLI]
    /// So do these, but not for every model, such as one that runs on this Mac.
    static let someModels: Set<AgentClient> = [.openCode, .cline]
}

extension Store {
    /// Looks at what was recorded since a time for agents whose tokens or results have stopped arriving.
    public func formatNotices(since: Date) throws -> [FormatNotice] {
        let rows = try pool.read {
            try Row.fetchAll(
                $0,
                sql: """
                    WITH good AS (
                      SELECT session, agent, MAX(ts) ts FROM usage
                      WHERE ts >= ?1 AND output > 0 AND input + cache_write + cache_read > 0 GROUP BY session, agent),
                    recent AS (SELECT session, agent, ts, kind, status FROM events WHERE ts >= ?1 AND copied = 0),
                    done AS (
                      SELECT session, agent, MAX(CASE WHEN kind = 'tool' AND status != 'running' THEN ts END) ts,
                        MAX(CASE WHEN kind IN ('prompt', 'reply') THEN ts END) said FROM recent GROUP BY session, agent)
                    SELECT s.client, s.version, s.machine, s.started, s.last, g.ts counted, d.ts finished,
                      EXISTS(SELECT 1 FROM usage u WHERE u.client = s.client AND u.model = s.model AND u.output > 0) known,
                      COUNT(DISTINCT CASE WHEN r.kind IN ('reply', 'tool') AND r.ts > COALESCE(g.ts, 0) THEN r.ts END) steps,
                      COUNT(DISTINCT CASE WHEN r.kind = 'prompt' AND r.ts > COALESCE(g.ts, 0) THEN r.ts END) prompts,
                      COUNT(DISTINCT CASE WHEN r.kind = 'tool' AND r.status = 'running' AND r.ts > COALESCE(d.ts, 0) AND r.ts < d.said THEN r.ts END) open
                    FROM recent r JOIN sessions s ON s.id = r.session
                      JOIN done d ON d.session = r.session AND d.agent = r.agent
                      LEFT JOIN good g ON g.session = r.session AND g.agent = r.agent
                    GROUP BY r.session, r.agent
                    """, arguments: [since.timeIntervalSince1970])
        }
        struct Seen {
            var client: AgentClient, version: String, machine: String, started: Double, last: Double, counts: Bool, finishes: Bool,
                noTokens: Bool, noResults: Bool
        }
        let seen = rows.compactMap { r -> Seen? in
            guard let c = AgentClient(rawValue: r["client"]) else { return nil }
            let steps: Int = r["steps"]
            let prompts: Int = r["prompts"]
            let open: Int = r["open"]
            let known: Bool = r["known"]
            let expects =
                FormatCheck.eachRequest.contains(c) || (FormatCheck.someModels.contains(c) && known)
                // Grok CLI records them at the end of a turn, and a turn can be long.
                || (c == .grokCLI && prompts >= 4)
            return Seen(
                client: c, version: r["version"], machine: r["machine"], started: r["started"], last: r["last"],
                counts: r["counted"] != nil, finishes: r["finished"] != nil,
                noTokens: expects && steps >= FormatCheck.steps, noResults: open >= FormatCheck.calls)
        }
        // A session begun later that has what this one lacks means the format can be read after all.
        func later(_ s: Seen, _ has: (Seen) -> Bool) -> Bool {
            seen.contains { $0.client == s.client && $0.machine == s.machine && $0.started > s.started && has($0) }
        }
        return FormatNotice.merged(
            seen.compactMap { s in
                var signs: Set<FormatNotice.Sign> = []
                if s.noTokens, !later(s, { $0.counts && !$0.noTokens }) { signs.insert(.tokens) }
                if s.noResults, !later(s, { $0.finishes && !$0.noResults }) { signs.insert(.results) }
                return signs.isEmpty
                    ? nil : FormatNotice(client: s.client, signs: signs, version: s.version, at: Date(timeIntervalSince1970: s.last))
            })
    }
}
