import Foundation
import GRDB

/// OpenAI Codex. One "rollout" file per session, a JSON record a line.
struct CodexAdapter: TranscriptAdapter {
    var root = (ProcessInfo.processInfo.environment["CODEX_HOME"] ?? home + "/.codex") + "/sessions"

    func discover() -> [SourceFile] {
        // sessions/2026/12/25/rollout-2026-12-25T10-00-00-<uuid>.jsonl
        children(root).flatMap(children).flatMap(children).flatMap(children).compactMap { f in
            let name = ((f as NSString).lastPathComponent as NSString).deletingPathExtension
            guard f.hasSuffix(".jsonl"), name.hasPrefix("rollout-"), name.count > 44 else { return nil }
            return SourceFile(client: .codex, path: f, nativeID: String(name.suffix(36)))
        }
    }

    func parse(_ o: JSON, line: LineScanner.Line, state s: inout FileState, out: Writer) throws {
        let ts = Parse.date(o.str("timestamp")) ?? s.last
        let p = o.obj("payload")
        s.touch(ts)
        switch (o.str("type"), p.str("type")) {
        case ("session_meta", _):
            s.cwd = p.str("cwd")
            s.version = p.str("cli_version")
            s.entrypoint = p.str("originator")
            s.branch = p.obj("git").str("branch")
        case ("turn_context", _):
            if !p.str("model").isEmpty { s.model = p.str("model") }
            if !p.str("cwd").isEmpty { s.cwd = p.str("cwd") }
            if !p.str("effort").isEmpty { s.effort = p.str("effort") }
            if !p.str("approval_policy").isEmpty { s.permissionMode = p.str("approval_policy") }
        case ("event_msg", "user_message"): try prompt(p.str("message"), ts: ts, line: line, state: &s, out: out)
        case ("response_item", "message"):
            let text = Parse.messageText(p["content"])
            if p.str("role") == "assistant" {
                guard !text.isEmpty else { return }
                s.ledger.add("Agent replies", text.utf8.count)
                try out.event(.reply, ts: ts, title: Parse.oneLine(text), preview: text, line: line)
            } else if p.str("role") == "user", !text.hasPrefix("<"), !text.hasPrefix("# AGENTS.md") {
                try prompt(text, ts: ts, line: line, state: &s, out: out)
            } else {
                s.ledger.add("Instructions and memory", text.utf8.count)
            }
        case ("response_item", "reasoning"):
            let text = p.list("summary").map { $0.str("text") }.joined(separator: "\n\n")
            guard !text.isEmpty else { return }
            s.ledger.add("Thinking", text.utf8.count)
            try out.event(.thinking, ts: ts, title: Parse.oneLine(text), preview: text, line: line)
        case ("response_item", "function_call"), ("response_item", "custom_tool_call"), ("response_item", "local_shell_call"):
            let raw = p.str("arguments").isEmpty ? p.str("input") : p.str("arguments")
            let input =
                ((try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? JSON) ?? (raw.isEmpty ? p.obj("action") : ["input": raw])
            let text = Parse.compact(input)
            let name = p.str("name").isEmpty ? "shell" : p.str("name")
            s.ledger.add("Tool calls", text.utf8.count)
            // A command is given as a list of words.
            let words = (input["command"] as? [String]).map { $0.joined(separator: " ") }
            try out.event(
                .tool, ts: ts, title: words.map(Parse.oneLine) ?? Parse.toolTitle(input), preview: text,
                tool: p.str("namespace").isEmpty ? name : "\(p.str("namespace"))__\(name)", callID: p.str("call_id"), status: "running",
                line: line)
        case ("response_item", "function_call_output"), ("response_item", "custom_tool_call_output"):
            let (text, failed) = Self.output(p["output"])
            s.ledger.add("Tool results", text.utf8.count)
            try out.finish(callID: p.str("call_id"), ts: ts, error: failed, result: text, line: line)
        case ("event_msg", "token_count"):
            let info = p.obj("info")
            let last = info.obj("last_token_usage")
            let total = info.obj("total_token_usage").int("total_tokens")
            // Another computer may use another account.
            let limits = PlanLimit.codex(p.obj("rate_limits"), ts: ts)
            if out.file.machine.isEmpty { for l in limits { try l.save(out.db) } }
            if !limits.isEmpty { try Self.onPlan(out.file.session, since: s.started, out.db) }
            if info.int("model_context_window") > 0 { s.contextWindow = info.int("model_context_window") }
            guard total > 0, !last.isEmpty else { return }
            s.contextTokens = last.int("total_tokens")
            // Cached tokens are counted inside the input, and reasoning inside the output.
            let read = last.int("cached_input_tokens")
            let write = last.int("cache_write_input_tokens")
            let input = max(0, last.int("input_tokens") - read - write)
            let output = last.int("output_tokens")
            let model = s.model.isEmpty ? "codex" : s.model
            // The same count is written again when only the rate limits changed; the running total tells them apart.
            try out.usage(
                id: "\(out.file.nativeID):\(total)", ts: ts, model: model, input: input, write: write, read: read, output: output,
                thinking: last.int("reasoning_output_tokens"),
                cost: Pricing.cost(model: model, input: input, write5m: write, write1h: 0, read: read, output: output))
        case ("compacted", _):
            s.compactions += 1
            s.ledger.compacted(before: s.contextTokens, after: 0)
            try out.event(.compaction, ts: ts, title: "Context compacted", preview: p.str("message"), line: line)
        case ("event_msg", "error"), ("event_msg", "stream_error"):
            try out.event(.error, ts: ts, title: "API error", preview: p.str("message"), status: "error", line: line)
        default: break
        }
    }

    /// Only a ChatGPT plan has these limits; with an API key there are none.
    static func onPlan(_ session: String, since: Double, _ db: Database) throws {
        try db.cachedStatement(
            sql: "INSERT INTO billing SELECT ?1, ?2, 'subscription' WHERE NOT EXISTS(SELECT 1 FROM billing WHERE session = ?1)"
        )
        .execute(arguments: [session, since])
    }

    /// Whether a file has a plan's limits. They come with the first request, so little of it is read.
    static func hasPlan(_ path: String) -> Bool {
        var found = false
        _ = try? LineScanner.scan(path: path, from: 0, budget: .max) { line in
            guard line.contains("\"rate_limits\""), let p = line.json()?.obj("payload"), p.str("type") == "token_count" else { return }
            found = !PlanLimit.codex(p.obj("rate_limits"), ts: 0).isEmpty
            if found { throw CancellationError() }
        }
        return found
    }

    /// A prompt is written twice, for the model and for the screen.
    private func prompt(_ text: String, ts: Double, line: LineScanner.Line, state s: inout FileState, out: Writer) throws {
        guard !text.isEmpty else { return }
        if s.pending.first == text {
            s.pending = []
            return
        }
        s.pending = [text]
        s.ledger.add("Your prompts", text.utf8.count)
        if s.title.isEmpty { s.title = Parse.oneLine(text) }
        try out.event(.prompt, ts: ts, title: Parse.oneLine(text), preview: text, line: line)
    }

    /// Older versions wrap the output in JSON; newer ones start plain text with an exit code.
    static func output(_ any: Any?) -> (String, Bool) {
        let text = (any as? JSON).map { $0.str("content") } ?? Parse.messageText(any)
        if let o = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? JSON, o["output"] is String {
            return (o.str("output"), o.obj("metadata").int("exit_code") != 0)
        }
        for mark in ["Process exited with code ", "Exit code: "] {
            if let r = text.range(of: mark), let code = Int(text[r.upperBound...].prefix { $0.isNumber || $0 == "-" }) {
                return (text, code != 0)
            }
        }
        return (text, (any as? JSON)?["success"] as? Bool == false)
    }
}

/// The Cursor app. Its conversation files hold what was said but no times, tokens or models.
struct CursorAdapter: TranscriptAdapter {
    var root = home + "/.cursor/projects"

    func discover() -> [SourceFile] {
        children(root).flatMap { children($0 + "/agent-transcripts") }.flatMap { d -> [SourceFile] in
            let id = ((d as NSString).lastPathComponent as NSString).deletingPathExtension
            if d.hasSuffix(".jsonl") { return [SourceFile(client: .grokDesktop, path: d, nativeID: id)] }
            let f = d + "/\(id).jsonl"
            return FileManager.default.fileExists(atPath: f) ? [SourceFile(client: .grokDesktop, path: f, nativeID: id)] : []
        }
    }

    func finish(_ file: SourceFile, state s: inout FileState) {
        // Another computer's folders can't be looked up here.
        if s.cwd.isEmpty, root == home + "/.cursor/projects" { s.cwd = Self.folder(ofTranscript: file.path) ?? "" }
    }

    /// The project folder of <projects>/<name>/agent-transcripts/….
    static func folder(ofTranscript path: String) -> String? {
        let parts = path.components(separatedBy: "/agent-transcripts/")
        return parts.count > 1 ? folder(named: (parts[0] as NSString).lastPathComponent) : nil
    }

    /// The name is the folder's path with a dash for every other character, so which folder it was
    /// takes a look at which ones exist.
    static func folder(named name: String, in root: String = "/") -> String? {
        func plain(_ s: String) -> String {
            String(s.unicodeScalars.map { $0.isASCII && CharacterSet.alphanumerics.contains($0) ? Character($0) : "-" })
        }
        func isFolder(_ p: String) -> Bool {
            var dir: ObjCBool = false
            return FileManager.default.fileExists(atPath: p, isDirectory: &dir) && dir.boolValue
        }
        var looked = 0
        func find(_ dir: String, _ rest: Substring) -> String? {
            looked += 1
            guard looked < 200 else { return nil }
            let base = dir.hasSuffix("/") ? dir : dir + "/"
            if isFolder(base + rest) { return base + rest }
            // Most folders have plain names. Trying those first avoids listing folders macOS guards, which would ask the user.
            var next = rest.split(separator: "-", omittingEmptySubsequences: false)
            while next.count > 1 {
                next.removeLast()
                let head = next.joined(separator: "-")
                if !head.isEmpty, isFolder(base + head), let found = find(base + head, rest.dropFirst(head.count + 1)) { return found }
            }
            if ["Desktop", "Documents", "Downloads", "Library"].contains((dir as NSString).lastPathComponent) { return nil }
            let names = ((try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []).filter { plain($0) != $0 }
            for n in names.sorted(by: { $0.count > $1.count }) {
                let p = plain(n)
                if rest == p, isFolder(base + n) { return base + n }
                if rest.hasPrefix(p + "-"), isFolder(base + n), let found = find(base + n, rest.dropFirst(p.count + 1)) { return found }
            }
            return nil
        }
        return name.isEmpty ? nil : find(root, name[...])
    }

    func parse(_ o: JSON, line: LineScanner.Line, state s: inout FileState, out: Writer) throws {
        let changed = (try? FileManager.default.attributesOfItem(atPath: out.file.path)[.modificationDate] as? Date)?.timeIntervalSince1970
        let ts = Parse.date(o.str("timestamp")) ?? max(s.last, changed ?? 0)
        s.touch(ts)
        for (i, b) in o.obj("message").list("content").enumerated() {
            if b.str("type") == "tool_use", o.str("role") == "assistant" {
                let input = b.obj("input")
                s.ledger.add("Tool calls", Parse.size(input))
                // Results are not saved, so a call is shown as finished.
                try out.event(
                    .tool, ts: ts, title: Parse.toolTitle(input), preview: Parse.compact(input), tool: b.str("name"),
                    callID: b.str("id").isEmpty ? "\(line.offset)-\(i)" : b.str("id"), status: "ok", line: line)
                continue
            }
            var t = b.str("text")
            if let a = t.range(of: "<user_query>"), let e = t.range(of: "</user_query>"), a.upperBound <= e.lowerBound {
                t = String(t[a.upperBound..<e.lowerBound])
            }
            t = t.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !t.isEmpty else { continue }
            let isPrompt = o.str("role") == "user"
            s.ledger.add(isPrompt ? "Your prompts" : "Agent replies", t.utf8.count)
            if isPrompt, s.title.isEmpty { s.title = Parse.oneLine(t) }
            try out.event(isPrompt ? .prompt : .reply, ts: ts, title: Parse.oneLine(t), preview: t, line: line)
        }
    }
}

extension Parse {
    /// Joins the text of a message whose parts are named input_text and output_text.
    static func messageText(_ any: Any?) -> String {
        if let s = any as? String { return s }
        return (any as? [JSON] ?? []).map { $0.str("text") }.filter { !$0.isEmpty }.joined(separator: "\n")
    }
}
