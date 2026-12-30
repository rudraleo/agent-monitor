import Foundation
import GRDB

/// Questions about the history, answered the same way for the command line and for agents.
/// Everything here only reads.
public struct Reports {
    public struct Table {
        public var columns: [String]
        public var rows: [[String: Any]]
        public var json: Data {
            get throws {
                try JSONSerialization.data(withJSONObject: rows, options: [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes])
            }
        }
        public var csv: Data {
            func cell(_ v: Any?) -> String {
                guard let v, !(v is NSNull) else { return "" }
                guard var s = v as? String else { return "\(v)" }
                // A spreadsheet would run text that starts like this as a formula.
                if let f = s.first, "=+-@\t\r".contains(f) { s = "'" + s }
                return s.contains(where: { ",\"\n\r\r\n".contains($0) }) ? "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\"" : s
            }
            return Data(
                ([columns] + rows.map { r in columns.map { cell(r[$0]) } }).map { $0.joined(separator: ",") + "\r\n" }.joined().utf8)
        }
    }
    public struct Kind: Sendable {
        public var name, about: String
        /// Whether it shows what was said in conversations.
        public var showsText = false
        var options: [String]
    }
    public static let all: [Kind] = [
        Kind(
            name: "overview", about: "Cost, tokens, tool calls and health for a period. Cost is at API list prices, split by who pays.",
            options: ["days"]),
        Kind(
            name: "sessions",
            about: "Agent sessions with cost, tokens, calls and failures. Sort by recent, cost, tokens, calls or failures.",
            options: ["days", "sort", "limit"]),
        Kind(
            name: "usage",
            about:
                "Requests, tokens and cost grouped by model, project, branch, agent or day. A session counts for the branch it was last on.",
            options: ["days", "by"]),
        Kind(
            name: "drivers",
            about: "What much of the cost has in common, such as long conversations or subagents, with a tip for each. Shares overlap.",
            options: ["days"]),
        Kind(
            name: "addons",
            about: "What the requests cost that Claude Code marks with a skill or an MCP server. One with both counts twice.",
            options: ["days", "limit"]),
        Kind(
            name: "pulls", about: "Pull requests that Claude Code opened, with the cost of the work that led to each.",
            options: ["days", "limit"]),
        Kind(
            name: "tools", about: "How often each tool was called, how often it failed and how long it took.", options: ["days", "limit"]),
        Kind(
            name: "alerts", about: "Recent alerts: agents that needed an answer, got stuck, kept failing or passed a limit.",
            options: ["limit"]),
        Kind(
            name: "prompts", about: "The prompts that cost the most, with the time, tokens and tool calls each took.", showsText: true,
            options: ["days", "limit"]),
        Kind(
            name: "risky",
            about:
                "Calls that can do harm that is hard to undo, or that open something secret, such as rm -rf, a forced push or reading a .env file.",
            showsText: true, options: ["days", "limit"]),
        Kind(name: "search", about: "Finds text in prompts, replies and tool calls.", showsText: true, options: ["query", "limit"]),
        Kind(
            name: "conversation", about: "What was said in one session, newest last. Takes a session id from the sessions report.",
            showsText: true, options: ["session", "limit"]),
    ]

    let store: Store
    /// Off, no prompt, reply, command or session name appears. A session's name is often its first prompt.
    let includesText: Bool
    /// The most rows one report returns.
    let most: Int
    public init(store: Store, includesText: Bool, most: Int = 200) {
        (self.store, self.includesText, self.most) = (store, includesText, most)
    }

    public func run(_ name: String, _ o: [String: Any] = [:], now: Date = .now) throws -> Table {
        guard let kind = Self.all.first(where: { $0.name == name }) else { throw ToolError("There is no report called \(name).") }
        guard includesText || !kind.showsText else { throw ToolError("This report shows conversation text, which is turned off.") }
        let r = Request(o, most: most, now: now)
        return switch name {
        case "overview": try overview(r)
        case "sessions": try sessions(r)
        case "usage": try usage(r)
        case "drivers": try drivers(r)
        case "addons": try addons(r)
        case "pulls": try pulls(r)
        case "prompts": try prompts(r)
        case "risky": try risky(r)
        case "tools": try tools(r)
        case "alerts": try alerts(r)
        case "search", "conversation": try events(r, isSearch: name == "search")
        default: throw ToolError("There is no report called \(name).")
        }
    }

    /// What was asked for, within what is allowed.
    private struct Request {
        let options: [String: Any]
        let days: Int
        let since: Date
        let limit: Int

        init(_ options: [String: Any], most: Int, now: Date) {
            self.options = options
            days = Self.int(options["days"], 7, 3650)
            since = options["since"] as? Date ?? now.addingTimeInterval(-Double(days) * 86400)
            limit = Self.int(options["limit"], min(25, most), most)
        }

        private static func int(_ option: Any?, _ usual: Int, _ max: Int) -> Int {
            let v = (option as? NSNumber)?.doubleValue ?? (option as? String).flatMap(Double.init) ?? Double(usual)
            return v.isFinite ? Int(Swift.min(Swift.max(v, 1), Double(max))) : usual
        }

        func choice(_ k: String, _ choices: [String]) throws -> String {
            let v = options[k] as? String ?? choices[0]
            guard choices.contains(v) else { throw ToolError("\(k) must be one of \(choices.joined(separator: ", ")).") }
            return v
        }
    }

    private func iso(_ d: Date) -> String { d.formatted(.iso8601) }
    private func money(_ v: Double?) -> Any { v.map { ($0 * 10000).rounded() / 10000 } ?? NSNull() }

    private func overview(_ r: Request) throws -> Table {
        let t = try store.totals(since: r.since)
        let b = try store.billing(since: r.since, planSince: ClaudeAccount.current()?.assumedFrom)
        let unpriced = try store.pool.read {
            try Int.fetchOne(
                $0, sql: "SELECT COUNT(*) FROM usage WHERE cost IS NULL AND agent != '\(Unlogged.agent)' AND ts >= ?",
                arguments: [r.since.timeIntervalSince1970]) ?? 0
        }
        let score = Health.score(Health.checks(try store.healthFacts(since: r.since), open: [], unseen: try store.unseenAlerts()))
        return Table(
            columns: [
                "days", "cost_usd", "api_charges_usd", "covered_by_plan_usd", "unknown_payer_usd", "tokens", "tool_calls",
                "failed_calls", "requests_without_price", "health",
            ],
            rows: [
                [
                    "days": r.days, "cost_usd": money(t.cost), "api_charges_usd": money(b.api),
                    "covered_by_plan_usd": money(b.subscription), "unknown_payer_usd": money(b.unknown), "tokens": t.tokens,
                    "tool_calls": t.toolCalls, "failed_calls": t.toolErrors, "requests_without_price": unpriced, "health": score,
                ]
            ])
    }

    private func sessions(_ r: Request) throws -> Table {
        let sort = try r.choice("sort", ["recent", "cost", "tokens", "calls", "failures"])
        var s = try store.sessions(since: r.since)
        switch sort {
        case "cost": s.sort { ($0.cost ?? 0) > ($1.cost ?? 0) }
        case "tokens": s.sort { $0.totalTokens > $1.totalTokens }
        case "calls": s.sort { $0.toolCalls > $1.toolCalls }
        case "failures": s.sort { $0.toolErrors > $1.toolErrors }
        default: break
        }
        let rows = s.prefix(r.limit).map { s -> [String: Any] in
            var row: [String: Any] = [
                "session": s.id, "agent": s.client.name, "project": s.project, "branch": s.branch, "model": s.model,
                "last_active": iso(s.lastActivity), "cost_usd": money(s.cost),
                "tokens": s.totalTokens, "tool_calls": s.toolCalls, "failed_calls": s.toolErrors, "subagents": s.subagents,
            ]
            if includesText { row["title"] = s.title }
            return row
        }
        return Table(
            columns: (includesText ? ["title"] : []) + [
                "agent", "project", "branch", "model", "last_active", "cost_usd", "tokens", "tool_calls", "failed_calls", "subagents",
                "session",
            ], rows: rows)
    }

    private func usage(_ r: Request) throws -> Table {
        let by = try r.choice("by", ["model", "project", "branch", "agent", "day"])
        if by == "day" {
            let rows = try store.pool.read {
                try Row.fetchAll(
                    $0,
                    sql: """
                        SELECT date(ts, 'unixepoch', 'localtime') d, COUNT(*) FILTER (WHERE agent != '\(Unlogged.agent)') n, SUM(input + cache_write + cache_read + output) t, SUM(cost) c
                        FROM usage WHERE ts >= ? GROUP BY d ORDER BY d
                        """, arguments: [r.since.timeIntervalSince1970])
            }
            return Table(
                columns: ["day", "requests", "tokens", "cost_usd"],
                rows: rows.map {
                    ["day": $0["d"] as String, "requests": $0["n"] as Int, "tokens": $0["t"] as Int, "cost_usd": money($0["c"])]
                })
        }
        let g: Store.Grouping = by == "model" ? .model : by == "project" ? .project : by == "branch" ? .branch : .client
        return Table(
            columns: [by, "requests", "new_input", "cache_written", "cache_read", "output", "cost_usd"],
            rows: try store.usage(since: r.since, by: g).map {
                [
                    by: $0.name, "requests": $0.requests, "new_input": $0.input, "cache_written": $0.cacheWrite,
                    "cache_read": $0.cacheRead, "output": $0.output, "cost_usd": money($0.cost),
                ]
            })
    }

    private func drivers(_ r: Request) throws -> Table {
        return Table(
            columns: ["driver", "share_percent", "cost_usd", "what", "tip"],
            rows: try store.costDrivers(since: r.since).map {
                [
                    "driver": $0.title, "share_percent": ($0.share * 100).rounded(), "cost_usd": money($0.cost), "what": $0.detail,
                    "tip": $0.tip,
                ]
            })
    }

    private func addons(_ r: Request) throws -> Table {
        return Table(
            columns: ["kind", "name", "requests", "cost_usd"],
            rows: try store.addons(since: r.since).prefix(r.limit).map {
                ["kind": $0.kind.rawValue, "name": $0.name, "requests": $0.requests, "cost_usd": money($0.cost)]
            })
    }

    private func pulls(_ r: Request) throws -> Table {
        return Table(
            columns: ["opened", "pull_request", "cost_usd", "url", "session"],
            rows: try store.pulls(since: r.since).suffix(r.limit).reversed().map {
                ["opened": iso($0.at), "pull_request": $0.name, "cost_usd": money($0.cost), "url": $0.url, "session": $0.session]
            })
    }

    private func prompts(_ r: Request) throws -> Table {
        return Table(
            columns: ["prompt", "time", "cost_usd", "minutes", "tool_calls", "tokens", "session"],
            rows: try store.prompts(since: r.since, limit: r.limit).map {
                [
                    "prompt": $0.text, "time": iso($0.at), "cost_usd": money($0.cost), "minutes": ($0.seconds / 6).rounded() / 10,
                    "tool_calls": $0.calls, "tokens": $0.tokens, "session": $0.session,
                ]
            })
    }

    private func risky(_ r: Request) throws -> Table {
        return Table(
            columns: ["time", "kind", "call", "status", "session"],
            rows: try store.risks(since: r.since, limit: r.limit).map {
                ["time": iso($0.at), "kind": $0.kind.label, "call": $0.what, "status": $0.status, "session": $0.session]
            })
    }

    private func tools(_ r: Request) throws -> Table {
        return Table(
            columns: ["tool", "calls", "failed", "average_ms", "longest_ms"],
            rows: try store.toolStats(since: r.since).prefix(r.limit).map {
                ["tool": $0.name, "calls": $0.calls, "failed": $0.errors, "average_ms": Int($0.averageMS), "longest_ms": Int($0.maxMS)]
            })
    }

    private func alerts(_ r: Request) throws -> Table {
        return Table(
            columns: ["time", "kind", "alert", "detail", "seen"],
            rows: try store.alerts(limit: r.limit).map {
                let m = WebhookMessage($0, includesNames: includesText)
                return ["time": iso($0.ts), "kind": $0.kind.rawValue, "alert": m.title, "detail": m.body, "seen": $0.seen]
            })
    }

    private func events(_ r: Request, isSearch: Bool) throws -> Table {
        var f = Store.EventFilter()
        f.limit = r.limit
        if isSearch {
            f.search = r.options["query"] as? String ?? ""
            guard !f.search.trimmingCharacters(in: .whitespaces).isEmpty else {
                throw ToolError("Enter the text to look for as query.")
            }
        } else {
            let id = r.options["session"] as? String ?? ""
            guard try store.pool.read({ try Bool.fetchOne($0, sql: "SELECT 1 FROM sessions WHERE id = ?", arguments: [id]) }) == true
            else {
                throw ToolError("There is no session with that id. The sessions report lists them.")
            }
            f.session = id
            f.kinds = [.prompt, .reply, .tool, .error]
        }
        var e = try store.events(f)
        if !isSearch { e.reverse() }
        return Table(
            columns: ["time", "kind", "text", "session"],
            rows: e.map {
                [
                    "time": iso($0.ts), "kind": $0.kind.rawValue, "tool": $0.tool,
                    "text": $0.excerpt ?? ($0.preview.isEmpty ? $0.title : $0.preview), "failed": $0.status == "error",
                    "session": $0.session,
                ]
            })
    }

    func schema(_ k: Kind) -> JSON {
        let known: [String: JSON] = [
            "days": ["type": "integer", "description": "How many days back to look. 7 if left out.", "minimum": 1],
            "limit": ["type": "integer", "description": "The most rows to return, up to 200.", "minimum": 1, "maximum": 200],
            "sort": ["type": "string", "enum": ["recent", "cost", "tokens", "calls", "failures"]],
            "by": ["type": "string", "enum": ["model", "project", "branch", "agent", "day"]],
            "query": ["type": "string", "description": "Text to find; case is ignored."],
            "session": ["type": "string", "description": "A session id from the sessions report."],
        ]
        return [
            "type": "object", "properties": known.filter { k.options.contains($0.key) },
            "required": k.options.filter { $0 == "query" || $0 == "session" }, "additionalProperties": false,
        ]
    }
}

/// Lets an agent read the history over the Model Context Protocol: one JSON message a line.
public struct HistoryServer {
    let reports: Reports
    public init(store: Store, includesText: Bool) { reports = Reports(store: store, includesText: includesText) }

    /// The answer to one message, or nil when it needs none.
    public func answer(_ line: Data) -> Data? {
        func reply(_ id: Any, _ body: JSON) -> Data? {
            try? JSONSerialization.data(
                withJSONObject: ["jsonrpc": "2.0", "id": id].merging(body) { a, _ in a }, options: [.withoutEscapingSlashes])
        }
        guard let o = (try? JSONSerialization.jsonObject(with: line)) as? JSON else {
            return reply(NSNull(), ["error": ["code": -32700, "message": "This is not JSON."]])
        }
        // Without an id it is a notification.
        guard let id = o["id"] else { return nil }
        let p = o.obj("params")
        switch o.str("method") {
        case "initialize":
            let wanted = p.str("protocolVersion")
            let known = ["2025-06-18", "2025-03-26", "2024-11-05"]
            return reply(
                id,
                [
                    "result": [
                        "protocolVersion": known.contains(wanted) ? wanted : known[0], "capabilities": ["tools": JSON()],
                        "serverInfo": ["name": "agent-monitor", "version": "1"],
                        "instructions":
                            "Read-only history of the AI coding agents on this Mac: cost, tokens, sessions, tools and alerts. Costs are estimates at API list prices.",
                    ] as JSON
                ])
        case "ping": return reply(id, ["result": JSON()])
        case "tools/list":
            let tools = Reports.all.filter { reports.includesText || !$0.showsText }.map { k -> JSON in
                [
                    "name": k.name, "description": k.about, "inputSchema": reports.schema(k),
                    "annotations": ["readOnlyHint": true, "openWorldHint": false],
                ]
            }
            return reply(id, ["result": ["tools": tools]])
        case "tools/call":
            do {
                let text = String(decoding: try reports.run(p.str("name"), p.obj("arguments")).json, as: UTF8.self)
                return reply(id, ["result": ["content": [["type": "text", "text": text]]]])
            } catch {
                return reply(id, ["result": ["content": [["type": "text", "text": error.localizedDescription]], "isError": true] as JSON])
            }
        default: return reply(id, ["error": ["code": -32601, "message": "Unknown method."]])
        }
    }
}
