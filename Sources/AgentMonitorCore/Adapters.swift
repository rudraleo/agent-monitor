import Foundation

/// One agent's on-disk format. Adapters are isolated: a format change in one client
/// stops only that client's rows.
protocol TranscriptAdapter: Sendable {
    func discover() -> [SourceFile]
    /// Cheap byte check that drops bulk rows before any JSON parsing.
    func skips(_ line: LineScanner.Line) -> Bool
    func parse(_ o: JSON, line: LineScanner.Line, state: inout FileState, out: Writer) throws
    /// Side files that sit next to the transcript, read once per update.
    func finish(_ file: SourceFile, state: inout FileState)
    /// For formats that are not one record a line: a number that changes when the file's content does.
    /// `records` then gives all of it, and what was stored before is replaced.
    func revision(_ file: SourceFile) -> Int64?
    func records(_ file: SourceFile) throws -> [JSON]
    /// Whether long text is kept while reading, because it can't be read back from its place in the file.
    var savesText: Bool { get }
}

extension TranscriptAdapter {
    func skips(_ line: LineScanner.Line) -> Bool { false }
    func finish(_ file: SourceFile, state: inout FileState) {}
    func revision(_ file: SourceFile) -> Int64? { nil }
    func records(_ file: SourceFile) throws -> [JSON] { [] }
    var savesText: Bool { false }
}

let home = FileManager.default.homeDirectoryForCurrentUser.path

func children(_ dir: String) -> [String] {
    ((try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []).map { dir + "/" + $0 }
}

private func object(at path: String) -> JSON {
    guard let d = FileManager.default.contents(atPath: path) else { return [:] }
    return (try? JSONSerialization.jsonObject(with: d)) as? JSON ?? [:]
}

// MARK: - Claude Code

struct ClaudeAdapter: TranscriptAdapter {
    var root = (ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"] ?? home + "/.claude") + "/projects"

    func discover() -> [SourceFile] {
        var found: [SourceFile] = []
        for project in children(root) {
            for item in children(project) {
                if item.hasSuffix(".jsonl") {
                    found.append(
                        SourceFile(
                            client: .claudeCode, path: item,
                            nativeID: ((item as NSString).lastPathComponent as NSString).deletingPathExtension))
                    continue
                }
                let session = (item as NSString).lastPathComponent
                for f in children(item + "/subagents") where f.hasSuffix(".jsonl") {
                    let name = ((f as NSString).lastPathComponent as NSString).deletingPathExtension
                    let meta = object(at: (f as NSString).deletingPathExtension + ".meta.json")
                    found.append(
                        SourceFile(
                            client: .claudeCode, path: f, nativeID: session, agent: name,
                            agentType: meta.str("agentType"), agentDescription: meta.str("description")))
                }
                found += workflows(item, session: session)
                let calls = item + "/subagents/\(Self.sideCalls)/calls.jsonl.record"
                if FileManager.default.fileExists(atPath: calls) {
                    found.append(SourceFile(client: .claudeCode, path: calls, nativeID: session, agent: Self.sideCalls))
                }
            }
        }
        return found
    }

    /// Requests Claude Code makes for itself, such as summing up a conversation to compact it. They have a file of their own,
    /// where what was sent names the model and what came back has the tokens. Those for web pages and searches leave tokens out.
    static let sideCalls = "model-calls"
    private func sideCall(_ o: JSON, state s: inout FileState, out: Writer) throws {
        let a = o.obj("attachment")
        let source = a.str("source")
        let came = a.obj("came")
        let u = came.obj("usage")
        guard a.str("type") == "model_call" else { return }
        // Two kinds can be under way at once, so the model is remembered for each.
        if !a.obj("sent").str("model").isEmpty { s.sent = (s.sent ?? [:]).merging([source: a.obj("sent").str("model")]) { $1 } }
        guard let model = s.sent?[source], !came.str("requestId").isEmpty, !u.isEmpty else { return }
        try usage(u, id: came.str("requestId"), model: model, ts: s.last, out: out)
    }

    /// The last title a person gave the session of this file.
    static func chosenTitle(in path: String) -> String? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe),
            let r = data.range(of: Data(#"{"type":"custom-title""#.utf8), options: .backwards),
            r.lowerBound == 0 || data[r.lowerBound - 1] == 10
        else { return nil }
        let end = data[r.lowerBound...].firstIndex(of: 10) ?? data.endIndex
        let title = ((try? JSONSerialization.jsonObject(with: data[r.lowerBound..<end])) as? JSON)?.str("customTitle") ?? ""
        return title.isEmpty ? nil : title
    }

    /// The folder a session began in names the folder its file is in. A session that moves about still belongs to that project.
    static func project(_ cwd: String, file: String) -> String? {
        let name = ((file as NSString).deletingLastPathComponent as NSString).lastPathComponent
        var dir = cwd
        while dir.count > 1 {
            if String(dir.map { $0.isASCII && ($0.isLetter || $0.isNumber) ? $0 : "-" }) == name { return dir }
            dir = (dir as NSString).deletingLastPathComponent
        }
        return nil
    }
    func finish(_ file: SourceFile, state s: inout FileState) {
        if file.agent.isEmpty, let p = Self.project(s.cwd, file: file.path) { s.cwd = p }
    }

    /// Agents started by a workflow have a folder for each run. The run's own file, written when
    /// it ends, holds the workflow's name and what each agent was for.
    private func workflows(_ dir: String, session: String) -> [SourceFile] {
        children(dir + "/subagents/workflows").flatMap { run -> [SourceFile] in
            let id = (run as NSString).lastPathComponent
            let o = object(at: dir + "/workflows/\(id).json")
            var name = o.str("workflowName").isEmpty ? o.str("name") : o.str("workflowName")
            if name.isEmpty, let script = children(dir + "/workflows/scripts").first(where: { $0.hasSuffix("-\(id).js") }) {
                name = String((script as NSString).lastPathComponent.dropLast(id.count + 4))
            }
            let steps = Dictionary(o.list("workflowProgress").map { ($0.str("agentId"), $0) }, uniquingKeysWith: { _, b in b })
            return children(run).filter { $0.hasSuffix(".jsonl") && ($0 as NSString).lastPathComponent.hasPrefix("agent-") }.map { f in
                let agent = ((f as NSString).lastPathComponent as NSString).deletingPathExtension
                let step = steps[String(agent.dropFirst(6))] ?? [:]
                return SourceFile(
                    client: .claudeCode, path: f, nativeID: session, agent: agent, agentType: "Workflow: " + (name.isEmpty ? id : name),
                    agentDescription: [step.str("phaseTitle"), step.str("label")].filter { !$0.isEmpty }.joined(separator: ": "))
            }
        }
    }

    func skips(_ l: LineScanner.Line) -> Bool {
        if l.hasPrefix("{\"type\":\"") {
            return l.hasPrefix("{\"type\":\"api-request-blob\"") || l.hasPrefix("{\"type\":\"data-flow-records\"")
                || l.hasPrefix("{\"type\":\"atis-latch\"") || l.hasPrefix("{\"type\":\"last-prompt\"")
                || l.hasPrefix("{\"type\":\"session-owner\"") || l.hasPrefix("{\"type\":\"api-request-route\"")
                || l.hasPrefix("{\"type\":\"file-history-snapshot\"") || l.hasPrefix("{\"type\":\"tools-used\"")
        }
        return l.contains("\"attachment\":{\"type\":\"prompt_snapshot\"", within: 4096)
            || l.contains("\"attachment\":{\"type\":\"deferred_tools_record\"", within: 4096)
    }

    func parse(_ o: JSON, line: LineScanner.Line, state s: inout FileState, out: Writer) throws {
        let ts = Parse.date(o.str("timestamp"))
        if let ts { s.touch(ts) }
        if out.file.agent == Self.sideCalls { return try sideCall(o, state: &s, out: out) }
        if s.cwd.isEmpty { s.cwd = o.str("cwd") }
        if !o.str("gitBranch").isEmpty { s.branch = o.str("gitBranch") }
        if !o.str("version").isEmpty { s.version = o.str("version") }
        if !o.str("entrypoint").isEmpty { s.entrypoint = o.str("entrypoint") }

        switch o.str("type") {
        case "ai-title":
            // Claude Code goes on writing its own title after the person has chosen one.
            if s.titleIsChosen != true {
                s.title = o.str("aiTitle")
                s.titleIsGenerated = true
            }
        case "custom-title":
            s.titleIsChosen = !o.str("customTitle").isEmpty
            if s.titleIsChosen == true {
                s.title = o.str("customTitle")
                s.titleIsGenerated = true
            }
        case "cost-state":
            if out.file.agent.isEmpty { try Unlogged.save(o, session: out.file.session, path: out.file.path, ts: s.last, out.db) }
        case "pr-link":
            if out.file.agent.isEmpty { try Pulls.save(o, session: out.file.session, path: out.file.path, ts: ts ?? s.last, out.db) }
        case "permission-mode":
            s.permissionMode = o.str("permissionMode")
        case "api-request":
            let effort = o.obj("params").obj("output_config").str("effort")
            if !effort.isEmpty { s.effort = effort }
        case "api-request-shape":
            let shape = o.obj("shape")
            let system = shape.list("system").reduce(0) { $0 + $1.str("text").utf8.count }
            if system > 0 { s.ledger.systemChars = system }
            let tools = shape.list("tools")
            if !tools.isEmpty {
                s.ledger.tools = Dictionary(
                    tools.map { ($0.str("name"), Parse.size($0)) }, uniquingKeysWith: max)
            }
        case "call-started":
            guard let ts else { return }
            let input = o.obj("input")
            try out.event(
                .tool, ts: ts, title: Parse.toolTitle(input), preview: Parse.compact(input),
                tool: o.str("name"), callID: o.str("toolUseId"), status: "running", line: line)
        case "user": try user(o, ts: ts ?? s.last, line: line, state: &s, out: out)
        case "assistant": try assistant(o, ts: ts ?? s.last, line: line, state: &s, out: out)
        case "system": try system(o, ts: ts ?? s.last, line: line, state: &s, out: out)
        case "attachment": try attachment(o, ts: ts ?? s.last, line: line, state: &s, out: out)
        default: break
        }
    }

    private func user(_ o: JSON, ts: Double, line: LineScanner.Line, state s: inout FileState, out: Writer) throws {
        let content = o.obj("message")["content"]
        let summary = o.bool("isCompactSummary")
        func prompt(_ text: String) throws {
            guard !text.isEmpty else { return }
            // The summary is already part of the token count carried over by compaction.
            if !summary { s.ledger.add("Your prompts", text.utf8.count) }
            guard !summary, !o.bool("isMeta") else { return }
            if s.title.isEmpty { s.title = Parse.claudeTitle(text) }
            try out.event(.prompt, ts: ts, title: Parse.oneLine(text), preview: text, line: line)
        }
        if let text = content as? String { return try prompt(text) }
        for b in content as? [JSON] ?? [] {
            if b.str("type") == "tool_result" {
                let text = Parse.text(b["content"])
                s.ledger.add("Tool results", text.utf8.count)
                let d = o.obj("permissionDecision")
                let how = [d.str("decision"), d.str("reasonType").isEmpty ? d.str("source") : d.str("reasonType")]
                    .filter { !$0.isEmpty }.joined(separator: " by ")
                try out.finish(
                    callID: b.str("tool_use_id"), ts: ts, error: b.bool("is_error"), result: text,
                    decision: how, line: line)
            } else {
                try prompt(Parse.text([b]))
            }
        }
    }

    private func assistant(_ o: JSON, ts: Double, line: LineScanner.Line, state s: inout FileState, out: Writer) throws {
        let m = o.obj("message")
        let model = m.str("model")
        for b in m.list("content") {
            switch b.str("type") {
            case "text":
                let t = b.str("text")
                s.ledger.add("Agent replies", t.utf8.count)
                if !t.isEmpty { try out.event(.reply, ts: ts, title: Parse.oneLine(t), preview: t, line: line) }
            case "thinking":
                let t = b.str("thinking")
                s.ledger.add("Thinking", t.utf8.count)
                if !t.isEmpty { try out.event(.thinking, ts: ts, title: Parse.oneLine(t), preview: t, line: line) }
            case "tool_use", "server_tool_use":
                let input = b.obj("input")
                let text = Parse.compact(input)
                s.ledger.add("Tool calls", text.utf8.count)
                try out.event(
                    .tool, ts: ts, title: Parse.toolTitle(input), preview: text, tool: b.str("name"),
                    callID: b.str("id"), status: "running", line: line)
            default: break
            }
        }
        guard model != "<synthetic>", !m.str("id").isEmpty, m["usage"] is JSON else { return }
        s.model = model
        s.contextWindow = Pricing.contextWindow(model: model)
        let u = m.obj("usage")
        s.contextTokens = ["input_tokens", "cache_creation_input_tokens", "cache_read_input_tokens", "output_tokens"].reduce(0) {
            $0 + u.int($1)
        }
        try usage(
            u, id: m.str("id"), model: model, ts: ts, skill: o.str("attributionSkill"), server: o.str("attributionMcpServer"), out: out)
    }

    private func usage(_ u: JSON, id: String, model: String, ts: Double, skill: String = "", server: String = "", out: Writer) throws {
        let write = u.int("cache_creation_input_tokens")
        let write1h = min(write, u.obj("cache_creation").int("ephemeral_1h_input_tokens"))
        let input = u.int("input_tokens")
        let read = u.int("cache_read_input_tokens")
        let output = u.int("output_tokens")
        try out.usage(
            id: id, ts: ts, model: model, input: input, write: write, write1h: write1h, read: read, output: output,
            thinking: u.obj("output_tokens_details").int("thinking_tokens"),
            cost: Pricing.cost(
                model: model, input: input, write5m: write - write1h, write1h: write1h, read: read,
                output: output, fast: u.str("speed") == "fast", usOnly: u.str("inference_geo") == "us"), skill: skill, server: server)
    }

    private func system(_ o: JSON, ts: Double, line: LineScanner.Line, state s: inout FileState, out: Writer) throws {
        switch o.str("subtype") {
        case "compact_boundary":
            let m = o.obj("compactMetadata")
            let before = m.int("preTokens")
            let after = m.int("postTokens")
            s.compactions += 1
            s.contextTokens = after
            s.ledger.compacted(before: before, after: after)
            try out.event(
                .compaction, ts: ts,
                title: "Context compacted from \(before.formatted()) to \(after.formatted()) tokens",
                preview: m.str("trigger") == "auto" ? "Automatic" : "Requested", line: line)
        case "api_error":
            let text = Parse.text(o["error"])
            try out.event(.error, ts: ts, title: "API error", preview: text.isEmpty ? o.str("content") : text, status: "error", line: line)
        case "stop_hook_summary":
            for h in o.list("hookInfos") {
                try out.event(
                    .hook, ts: ts, title: "Stop hook", preview: h.str("command"), tool: "Stop",
                    status: "ok", durationMS: h.int("durationMs"), line: line)
            }
        default: break
        }
    }

    private func attachment(_ o: JSON, ts: Double, line: LineScanner.Line, state s: inout FileState, out: Writer) throws {
        let a = o.obj("attachment")
        let type = a.str("type")
        if type.hasPrefix("hook_"), !a.str("hookName").isEmpty {
            let code = a.int("exitCode")
            try out.event(
                .hook, ts: ts, title: a.str("hookName"),
                preview: [a.str("command"), a.str("stdout"), a.str("stderr")].filter { !$0.isEmpty }.joined(separator: "\n"),
                tool: a.str("hookEvent"), status: code == 0 ? "ok" : "error",
                durationMS: a["durationMs"] == nil ? nil : a.int("durationMs"), line: line)
        }
        let group =
            type.contains("skill")
            ? "Skills"
            : type.hasPrefix("instructions") || type.contains("memory")
                ? "Instructions and memory"
                : type.hasPrefix("mcp_")
                    ? "MCP instructions"
                    : type.contains("file") || type.contains("directory") ? "Attached files" : "System reminders"
        s.ledger.add(group, Parse.size(a))
    }
}

// MARK: - Grok CLI

struct GrokAdapter: TranscriptAdapter {
    var root = (ProcessInfo.processInfo.environment["GROK_HOME"] ?? home + "/.grok") + "/sessions"

    func discover() -> [SourceFile] {
        children(root).flatMap(children).compactMap { dir in
            let f = dir + "/updates.jsonl"
            guard FileManager.default.fileExists(atPath: f) else { return nil }
            return SourceFile(client: .grokCLI, path: f, nativeID: (dir as NSString).lastPathComponent)
        }
    }

    func parse(_ o: JSON, line: LineScanner.Line, state s: inout FileState, out: Writer) throws {
        let p = o.obj("params")
        let meta = p.obj("_meta")
        let u = p.obj("update")
        let ms = meta.int("agentTimestampMs")
        let ts = ms > 0 ? Double(ms) / 1000 : Double(o.int("timestamp"))
        s.touch(ts)
        if meta.int("totalTokens") > 0 { s.contextTokens = meta.int("totalTokens") }

        switch u.str("sessionUpdate") {
        case "user_message_chunk":
            let t = Parse.text([u.obj("content")])
            s.ledger.add("Your prompts", t.utf8.count)
            if s.title.isEmpty { s.title = Parse.oneLine(t) }
            try out.event(.prompt, ts: ts, title: Parse.oneLine(t), preview: t, line: line)
        case "agent_message_chunk":
            let t = Parse.text([u.obj("content")])
            s.ledger.add("Agent replies", t.utf8.count)
            try out.event(.reply, ts: ts, title: Parse.oneLine(t), preview: t, line: line)
        case "agent_thought_chunk":
            let t = Parse.text([u.obj("content")])
            s.ledger.add("Thinking", t.utf8.count)
            try out.event(.thinking, ts: ts, title: Parse.oneLine(t), preview: t, line: line)
        case "tool_call":
            let input = u.obj("rawInput")
            let text = Parse.compact(input)
            s.ledger.add("Tool calls", text.utf8.count)
            let name = u.obj("_meta").obj("x.ai/tool").str("name")
            try out.event(
                .tool, ts: ts, title: Parse.toolTitle(input), preview: text,
                tool: name.isEmpty ? u.str("title") : name, callID: u.str("toolCallId"), status: "running", line: line)
        case "tool_call_update":
            guard ["completed", "failed"].contains(u.str("status")) else { return }
            var t = Parse.text(u["content"])
            if t.isEmpty { t = Parse.text(u["rawOutput"]) }
            s.ledger.add("Tool results", t.utf8.count)
            try out.finish(
                callID: u.str("toolCallId"), ts: ts, error: u.str("status") == "failed", result: t, line: line)
        case "plan":
            let steps = u.list("entries").map { "\($0.str("status") == "completed" ? "✓" : "○") \($0.str("content"))" }
            try out.event(
                .plan, ts: ts, title: "Plan with \(steps.count) steps", preview: steps.joined(separator: "\n"), line: line)
        case "hook_execution":
            try out.event(
                .hook, ts: ts, title: u.str("event_name"), preview: Parse.text(u["runs"]),
                tool: u.str("event_name"), status: "ok", line: line)
        case "turn_completed":
            let usage = u.obj("usage")
            for (model, any) in usage.obj("modelUsage") {
                guard let m = any as? JSON else { continue }
                s.model = model
                let read = m.int("cachedReadTokens")
                // Grok counts cached tokens inside inputTokens, and records its own
                // cost at ten billion ticks to the dollar.
                try out.usage(
                    id: "\(p.str("sessionId")):\(u.str("prompt_id")):\(model)", ts: ts, model: model,
                    input: max(0, m.int("inputTokens") - read), write: m.int("cacheCreationTokens"),
                    read: read, output: m.int("outputTokens"), thinking: m.int("reasoningTokens"),
                    cost: m["costUsdTicks"] == nil ? nil : Double(m.int("costUsdTicks")) / 1e10)
            }
        default: break
        }
    }

    func finish(_ file: SourceFile, state s: inout FileState) {
        let dir = (file.path as NSString).deletingLastPathComponent
        let m = object(at: dir + "/summary.json")
        s.cwd = m.obj("info").str("cwd")
        s.branch = m.str("head_branch")
        s.effort = m.str("reasoning_effort")
        if !m.str("generated_title").isEmpty { s.title = m.str("generated_title") }
        if !m.str("current_model_id").isEmpty { s.model = m.str("current_model_id") }
        let sig = object(at: dir + "/signals.json")
        s.contextWindow = sig.int("contextWindowTokens")
        if sig.int("contextTokensUsed") > 0 { s.contextTokens = sig.int("contextTokensUsed") }
        s.compactions = sig.int("compactionCount")
        s.ledger.systemChars =
            (try? FileManager.default.attributesOfItem(atPath: dir + "/system_prompt.txt")[.size] as? Int) ?? 0
        if let d = FileManager.default.contents(atPath: dir + "/tool_definitions.json"),
            let list = (try? JSONSerialization.jsonObject(with: d)) as? [JSON]
        {
            s.ledger.tools = Dictionary(
                list.map { t in
                    let name = t.str("name").isEmpty ? t.obj("function").str("name") : t.str("name")
                    return (name, Parse.size(t))
                }, uniquingKeysWith: max)
        }
    }
}

// MARK: - Antigravity

struct AntigravityAdapter: TranscriptAdapter {
    var root = home + "/.gemini"

    func discover() -> [SourceFile] {
        children(root).filter { ($0 as NSString).lastPathComponent.hasPrefix("antigravity") }
            .flatMap { children($0 + "/brain") }.compactMap { dir in
                let f = dir + "/.system_generated/logs/transcript_full.jsonl"
                guard FileManager.default.fileExists(atPath: f) else { return nil }
                return SourceFile(client: .antigravity, path: f, nativeID: (dir as NSString).lastPathComponent)
            }
    }

    func parse(_ o: JSON, line: LineScanner.Line, state s: inout FileState, out: Writer) throws {
        let ts = Parse.date(o.str("created_at")) ?? s.last
        s.touch(ts)
        let content = o.str("content")
        let step = o.int("step_index")
        switch o.str("type") {
        case "USER_INPUT":
            let t = Self.request(content)
            s.ledger.add("Your prompts", content.utf8.count)
            if s.title.isEmpty { s.title = Parse.oneLine(t) }
            try out.event(.prompt, ts: ts, title: Parse.oneLine(t), preview: t, line: line)
        case "PLANNER_RESPONSE":
            let thinking = o.str("thinking")
            if !thinking.isEmpty {
                s.ledger.add("Thinking", thinking.utf8.count)
                try out.event(.thinking, ts: ts, title: Parse.oneLine(thinking), preview: thinking, line: line)
            }
            if !content.isEmpty {
                s.ledger.add("Agent replies", content.utf8.count)
                try out.event(.reply, ts: ts, title: Parse.oneLine(content), preview: content, line: line)
            }
            s.pending = []
            for (i, call) in o.list("tool_calls").enumerated() {
                let args = call.obj("args")
                let id = "\(step)-\(i)"
                s.pending.append(id)
                s.ledger.add("Tool calls", Parse.size(args))
                if let cwd = args["Cwd"] as? String, s.cwd.isEmpty {
                    s.cwd = cwd.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
                }
                try out.event(
                    .tool, ts: ts, title: Parse.toolTitle(args), preview: Parse.compact(args),
                    tool: call.str("name"), callID: id, status: "running", line: line)
            }
            let model = o.str("model")
            guard !model.isEmpty else { return }
            s.model = model
            let input = o.int("input_tokens")
            let read = o.int("cache_read_tokens")
            let output = o.int("output_tokens")
            s.contextTokens = input + read + output
            try out.usage(
                id: "\(out.file.nativeID):\(step)", ts: ts, model: model, input: input, write: 0,
                read: read, output: output, thinking: 0,
                cost: Pricing.cost(model: model, input: input, write5m: 0, write1h: 0, read: read, output: output))
        case "GENERIC":
            s.ledger.add("Tool results", content.utf8.count)
            guard !s.pending.isEmpty else { return }
            let failed = o.str("status") == "ERROR" || o.int("exit_code") != 0
            try out.finish(
                callID: s.pending.removeFirst(), ts: ts, error: failed,
                result: o.str("error").isEmpty ? content : o.str("error"), line: line)
        case "CHECKPOINT":
            s.compactions += 1
            s.ledger.compacted(before: s.contextTokens, after: 0)
            try out.event(.compaction, ts: ts, title: "Checkpoint", preview: content, line: line)
        default:
            s.ledger.add("System reminders", content.utf8.count)
        }
    }

    /// The prompt is wrapped with editor metadata; show only what was typed.
    static func request(_ s: String) -> String {
        guard let a = s.range(of: "<USER_REQUEST>"), let b = s.range(of: "</USER_REQUEST>"),
            a.upperBound <= b.lowerBound
        else { return s }
        return s[a.upperBound..<b.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
