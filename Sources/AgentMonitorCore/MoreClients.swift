import Foundation
import GRDB

// Readers for agents whose formats are published in their own source code. None of them reads settings or sign-ins.

private func file(_ path: String) -> JSON {
    ((try? JSONSerialization.jsonObject(with: FileManager.default.contents(atPath: path) ?? Data())) as? JSON) ?? [:]
}
private func name(_ path: String) -> String { (path as NSString).lastPathComponent }
private func stem(_ path: String) -> String { (name(path) as NSString).deletingPathExtension }
private func changed(_ path: String) -> Int64 {
    var st = stat()
    return stat(path, &st) == 0 ? Int64(st.st_mtimespec.tv_sec) * 1000 + Int64(st.st_mtimespec.tv_nsec) / 1_000_000 : 0
}
private func seconds(_ any: Any?) -> Double? { (any as? NSNumber).map { $0.doubleValue / 1000 }.flatMap { $0 > 0 ? $0 : nil } }

extension Writer {
    /// Something said, known by its id, so a record that is written again replaces the first.
    func say(_ kind: EventKind, _ id: String, _ text: String, ts: Double, status: String = "", line: LineScanner.Line) throws {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        try event(kind, ts: ts, title: Parse.oneLine(text), preview: text, callID: "\(kind.rawValue):\(id)", status: status, line: line)
    }
    func call(_ id: String, _ tool: String, _ input: JSON, ts: Double, line: LineScanner.Line) throws {
        try event(
            .tool, ts: ts, title: Parse.toolTitle(input), preview: Parse.compact(input), tool: tool, callID: id, status: "running",
            line: line)
    }
}

// MARK: - Gemini CLI

/// ~/.gemini/tmp/<project>/chats/session-<time>-<id>.jsonl. A message is written again as it grows.
/// Versions before 2026 wrote one JSON file instead.
struct GeminiAdapter: TranscriptAdapter {
    var root = home + "/.gemini/tmp"
    var savesText: Bool { true }

    func discover() -> [SourceFile] {
        children(root).flatMap { project -> [SourceFile] in
            let chats = children(project + "/chats")
            let sessions = chats.filter { name($0).hasPrefix("session-") && ($0.hasSuffix(".jsonl") || $0.hasSuffix(".json")) }
            let main = sessions.map { SourceFile(client: .geminiCLI, path: $0, nativeID: stem($0)) }
            // A subagent's folder has its parent's whole id; the parent's file name ends with the start of it.
            let subs = chats.filter { !$0.hasSuffix(".json") && !$0.hasSuffix(".jsonl") }.flatMap { dir -> [SourceFile] in
                guard let parent = sessions.first(where: { stem($0).hasSuffix("-" + name(dir).prefix(8)) }) else { return [] }
                return children(dir).filter { $0.hasSuffix(".jsonl") }.map {
                    SourceFile(client: .geminiCLI, path: $0, nativeID: stem(parent), agent: stem($0), agentType: "Subagent")
                }
            }
            return main + subs
        }
    }
    func revision(_ f: SourceFile) -> Int64? { f.path.hasSuffix(".json") ? changed(f.path) : nil }
    func records(_ f: SourceFile) throws -> [JSON] { [file(f.path)] }

    func parse(_ o: JSON, line: LineScanner.Line, state s: inout FileState, out: Writer) throws {
        if let t = Parse.date(o.str("startTime")) { s.touch(t) }
        let set = o.obj("$set")
        for title in [o.str("summary"), set.str("summary")] where !title.isEmpty {
            (s.title, s.titleIsGenerated) = (Parse.oneLine(title), true)
        }
        for m in o["type"] != nil ? [o] : o.list("messages") + set.list("messages") { try message(m, line, &s, out) }
    }

    private func message(_ m: JSON, _ line: LineScanner.Line, _ s: inout FileState, _ out: Writer) throws {
        let id = m.str("id")
        let ts = Parse.date(m.str("timestamp")) ?? s.last
        guard !id.isEmpty else { return }
        s.touch(ts)
        let text = Self.text(m["displayContent"] ?? m["content"])
        switch m.str("type") {
        case "user":
            if s.title.isEmpty { s.title = Parse.oneLine(text) }
            try out.say(.prompt, id, text, ts: ts, line: line)
        case "gemini":
            for (i, t) in m.list("thoughts").enumerated() {
                try out.say(
                    .thinking, "\(id):\(i)", [t.str("subject"), t.str("description")].filter { !$0.isEmpty }.joined(separator: "\n"),
                    ts: Parse.date(t.str("timestamp")) ?? ts, line: line)
            }
            try out.say(.reply, id, text, ts: ts, line: line)
            for c in m.list("toolCalls") {
                let started = Parse.date(c.str("timestamp")) ?? ts
                let status = c.str("status")
                try out.call(c.str("id"), c.str("name"), c.obj("args"), ts: started, line: line)
                guard ["success", "error", "cancelled"].contains(status) else { continue }
                let shown = c["resultDisplay"] as? String ?? Self.text(c["result"])
                try out.finish(
                    callID: c.str("id"), ts: started, error: status == "error", result: shown,
                    decision: status == "cancelled" ? "Cancelled" : "", isTimed: false, line: line)
            }
            let t = m.obj("tokens")
            guard !t.isEmpty else { return }
            // Cached tokens are counted inside the input; thinking is not counted inside the output.
            let read = t.int("cached")
            let input = max(0, t.int("input") - read)
            let thinking = t.int("thoughts")
            let output = t.int("output") + thinking
            if out.file.agent.isEmpty { s.contextTokens = t.int("input") + output }
            if !m.str("model").isEmpty { s.model = m.str("model") }
            try out.usage(
                id: "\(out.file.path.hashValueForever):\(id)", ts: ts, model: s.model, input: input, write: 0, read: read, output: output,
                thinking: thinking,
                cost: Pricing.cost(model: s.model, input: input, write5m: 0, write1h: 0, read: read, output: output))
        case "error": try out.say(.error, id, text, ts: ts, status: "error", line: line)
        default: break
        }
    }

    func finish(_ f: SourceFile, state s: inout FileState) {
        guard s.cwd.isEmpty, let r = f.path.range(of: "/chats/") else { return }
        s.cwd =
            (try? String(contentsOfFile: f.path[..<r.lowerBound] + "/.project_root", encoding: .utf8))?.trimmingCharacters(
                in: .whitespacesAndNewlines) ?? ""
    }

    /// Text of a message or a tool's result, in the form the Gemini API uses.
    static func text(_ any: Any?) -> String {
        if let s = any as? String { return s }
        let parts = any as? [Any] ?? (any as? JSON).map { [$0] } ?? []
        return parts.compactMap { p -> String? in
            guard let o = p as? JSON else { return p as? String }
            let r = o.obj("functionResponse").obj("response")
            if !r.isEmpty { return ["output", "error"].map(r.str).first { !$0.isEmpty } ?? Parse.compact(r) }
            return o["text"] as? String
        }.joined(separator: "\n")
    }
}

extension String {
    /// The same in every run, unlike `hashValue`.
    var hashValueForever: String {
        String(utf8.reduce(UInt64(14_695_981_039_346_656_037)) { ($0 ^ UInt64($1)) &* 1_099_511_628_211 }, radix: 36)
    }
}

// MARK: - Copilot CLI

/// ~/.copilot/session-state/<id>/events.jsonl
struct CopilotAdapter: TranscriptAdapter {
    var root = (ProcessInfo.processInfo.environment["COPILOT_HOME"] ?? home + "/.copilot") + "/session-state"
    var savesText: Bool { true }

    func discover() -> [SourceFile] {
        children(root).compactMap { d in
            let f = d + "/events.jsonl"
            return FileManager.default.fileExists(atPath: f) ? SourceFile(client: .copilotCLI, path: f, nativeID: name(d)) : nil
        }
    }

    func parse(_ o: JSON, line: LineScanner.Line, state s: inout FileState, out: Writer) throws {
        let ts = Parse.date(o.str("timestamp")) ?? s.last
        let d = o.obj("data")
        let id = o.str("id")
        s.touch(ts)
        func place(_ c: JSON) {
            if !c.str("cwd").isEmpty { s.cwd = c.str("cwd") }
            if !c.str("branch").isEmpty { s.branch = c.str("branch") }
        }
        switch o.str("type") {
        case "session.start", "session.resume":
            place(d.obj("context"))
            if !d.str("copilotVersion").isEmpty { s.version = d.str("copilotVersion") }
            if !d.str("selectedModel").isEmpty { s.model = d.str("selectedModel") }
        case "session.context_changed": place(d)
        case "session.title_changed": (s.title, s.titleIsGenerated) = (Parse.oneLine(d.str("title")), true)
        case "session.model_change": if !d.str("newModel").isEmpty { s.model = d.str("newModel") }
        case "user.message":
            if s.title.isEmpty { s.title = Parse.oneLine(d.str("content")) }
            try out.say(.prompt, id, d.str("content"), ts: ts, line: line)
        case "assistant.message":
            if !d.str("model").isEmpty { s.model = d.str("model") }
            try out.say(.thinking, id, d.str("reasoningText"), ts: ts, line: line)
            try out.say(.reply, id, d.str("content"), ts: ts, line: line)
        case "tool.execution_start": try out.call(d.str("toolCallId"), d.str("toolName"), d.obj("arguments"), ts: ts, line: line)
        case "tool.execution_complete":
            let failed = d["success"] as? Bool == false
            let r = d.obj("result")
            try out.finish(
                callID: d.str("toolCallId"), ts: ts, error: failed,
                result: failed
                    ? d.obj("error").str("message") : r.str("detailedContent").isEmpty ? r.str("content") : r.str("detailedContent"),
                line: line)
        case "session.error": try out.say(.error, id, d.str("message"), ts: ts, status: "error", line: line)
        case "session.compaction_complete":
            s.compactions += 1
            try out.event(.compaction, ts: ts, title: "Context compacted", callID: "compaction:" + id, line: line)
        case "session.usage_record":
            // One for each request, so the totals written at the end are not needed as well.
            s.counts = s.counts ?? [:]
            s.counts!["receipts"] = [1]
            if !d.obj("usage").str("model").isEmpty { s.model = d.obj("usage").str("model") }
            let u = d.obj("usage")
            let from = d.obj("accounting")
            let n = from.int("sequence")
            let key = n > 0 && !from.str("sourceSessionId").isEmpty ? "\(from.str("sourceSessionId")):\(n)" : "\(out.file.nativeID):\(id)"
            try usage(
                key, ts, u.str("model").isEmpty ? s.model : u.str("model"), u,
                nano: d.obj("copilotUsage").nano ?? u.obj("copilotUsage").nano, out)
        case "session.shutdown":
            guard s.counts?["receipts"] == nil else { return }
            for (model, any) in d.obj("modelMetrics") {
                // The totals go on growing when a session is resumed, so only what is new counts.
                guard let m = any as? JSON else { continue }
                let u = m.obj("usage")
                let names = ["inputTokens", "outputTokens", "cacheReadTokens", "cacheWriteTokens"]
                let nano = m.nano.map { Int($0) }
                let total = names.map(u.int) + [nano ?? 0]
                let old = s.counts?[model] ?? [0, 0, 0, 0, 0]
                let new = zip(total, old).map { max(0, $0 - $1) }
                s.counts = s.counts ?? [:]
                s.counts![model] = total
                guard new.contains(where: { $0 > 0 }) else { continue }
                try usage(
                    "\(out.file.nativeID):\(id):\(model)", ts, model, Dictionary(uniqueKeysWithValues: zip(names, new.map { $0 as Any })),
                    nano: nano == nil ? nil : Double(new[4]), summed: true, out)
            }
        default: break
        }
    }

    private func usage(_ id: String, _ ts: Double, _ model: String, _ u: JSON, nano: Double?, summed: Bool = false, _ out: Writer) throws {
        let read = u.int("cacheReadTokens")
        let write = u.int("cacheWriteTokens")
        let input = max(0, u.int("inputTokens") - read - write)
        let output = u.int("outputTokens")
        // A billion of these units is one GitHub credit, a cent.
        try out.usage(
            id: id, ts: ts, model: model, input: input, write: write, read: read, output: output, thinking: u.int("reasoningTokens"),
            cost: nano.map { $0 / 1e11 }
                ?? Pricing.cost(model: model, input: input, write5m: write, write1h: 0, read: read, output: output, summed: summed))
    }
}
extension JSON { fileprivate var nano: Double? { (self["totalNanoAiu"] as? NSNumber)?.doubleValue } }

// MARK: - Cline

/// The VS Code extension's tasks and the command line's sessions. Each file is one list that is written again as a whole.
struct ClineAdapter: TranscriptAdapter {
    var roots =
        [home + "/.cline", home + "/.cline/data"]
        + ["Code", "Code - Insiders", "Cursor", "Windsurf", "VSCodium"].map {
            home + "/Library/Application Support/\($0)/User/globalStorage/saoudrizwan.claude-dev"
        }
    var savesText: Bool { true }

    func discover() -> [SourceFile] {
        roots.flatMap { root -> [SourceFile] in
            let tasks = children(root + "/tasks").map { SourceFile(client: .cline, path: $0 + "/ui_messages.json", nativeID: name($0)) }
            let sessions = children(root + "/sessions").map {
                SourceFile(client: .cline, path: $0 + "/\(name($0)).messages.json", nativeID: name($0))
            }
            return (tasks + sessions).filter { FileManager.default.fileExists(atPath: $0.path) }
        }
    }
    func revision(_ f: SourceFile) -> Int64? { changed(f.path) }

    func records(_ f: SourceFile) throws -> [JSON] {
        let dir = (f.path as NSString).deletingLastPathComponent
        let any = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: f.path)))
        guard f.path.hasSuffix("ui_messages.json") else {
            let m = file(dir + "/\(f.nativeID).json")
            return [["about": ["cwd": m.str("cwd"), "model": m.str("model")]]]
                + ((any as? JSON)?.list("messages") ?? []).map { ["message": $0] }
        }
        let history = dir + "/../../state/taskHistory.json"
        let all = (try? JSONSerialization.jsonObject(with: FileManager.default.contents(atPath: history) ?? Data())) as? [JSON] ?? []
        let m = all.first { $0.str("id") == f.nativeID } ?? [:]
        return [["about": ["cwd": m.str("cwdOnTaskInitialization"), "model": m.str("modelId"), "title": m.str("task")]]]
            + (any as? [JSON] ?? [])
    }

    func parse(_ o: JSON, line: LineScanner.Line, state s: inout FileState, out: Writer) throws {
        if o["about"] != nil {
            let a = o.obj("about")
            (s.cwd, s.model, s.title) = (a.str("cwd"), a.str("model"), Parse.oneLine(a.str("title")))
            return
        }
        if o["message"] != nil { return try session(o.obj("message"), line, &s, out) }
        guard o["partial"] as? Bool != true, let ts = seconds(o["ts"]) else { return }
        s.touch(ts)
        let id = "\(line.offset)"
        let text = o.str("text")
        let inner = ((try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? JSON) ?? [:]
        let model = o.obj("modelInfo").str("modelId")
        if !model.isEmpty { s.model = model }
        switch o.str("type") == "say" ? o.str("say") : "ask:" + o.str("ask") {
        case "task", "user_feedback":
            if s.title.isEmpty { s.title = Parse.oneLine(text) }
            try out.say(.prompt, id, text, ts: ts, line: line)
        case "text", "completion_result": try out.say(.reply, id, text, ts: ts, line: line)
        case "reasoning": try out.say(.thinking, id, text.isEmpty ? o.str("reasoning") : text, ts: ts, line: line)
        case "error", "diff_error", "ask:api_req_failed": try out.say(.error, id, text, ts: ts, status: "error", line: line)
        case "command", "ask:command":
            try out.call(id, "command", ["command": text], ts: ts, line: line)
            s.pending = [id]
        case "command_output":
            guard let c = s.pending.first else { return }
            try out.finish(callID: c, ts: ts, error: false, result: text, line: line)
            s.pending = []
        case "tool", "ask:tool":
            try out.call(id, inner.str("tool"), inner.filter { $0.key != "tool" }, ts: ts, line: line)
            // Whether it worked, and how long it took, is not part of the record.
            try out.finish(callID: id, ts: ts, error: false, result: "", isTimed: false, line: line)
        case "use_mcp_server", "ask:use_mcp_server":
            try out.call(
                id, "mcp__\(inner.str("serverName"))__\(inner.str("toolName"))", ["arguments": inner.str("arguments")], ts: ts, line: line)
            s.pending = [id]
        case "mcp_server_response":
            guard let c = s.pending.first else { return }
            try out.finish(callID: c, ts: ts, error: false, result: text, line: line)
            s.pending = []
        case "api_req_started" where inner["tokensIn"] != nil:
            let input = inner.int("tokensIn")
            let write = inner.int("cacheWrites")
            let read = inner.int("cacheReads")
            let output = inner.int("tokensOut")
            s.contextTokens = input + write + read + output
            try out.usage(
                id: "\(out.file.nativeID):\(id)", ts: ts, model: s.model, input: input, write: write, read: read, output: output,
                thinking: 0,
                cost: (inner["cost"] as? NSNumber)?.doubleValue
                    ?? Pricing.cost(model: s.model, input: input, write5m: write, write1h: 0, read: read, output: output))
        case "compaction" where inner.str("status") == "completed":
            s.compactions += 1
            try out.event(.compaction, ts: ts, title: "Context compacted", callID: "compaction:" + id, line: line)
        default: break
        }
    }

    /// The command line keeps messages in the form the model's API uses.
    private func session(_ m: JSON, _ line: LineScanner.Line, _ s: inout FileState, _ out: Writer) throws {
        let ts = seconds(m["ts"]) ?? Parse.date(m.str("timestamp")) ?? s.last
        let id = "\(line.offset)"
        let isUser = m.str("role") == "user"
        guard ts > 0 else { return }
        s.touch(ts)
        let blocks = m["content"] is String ? [["type": "text", "text": m.str("content")]] : m.list("content")
        for (i, b) in blocks.enumerated() {
            switch b.str("type") {
            case "text":
                if isUser, s.title.isEmpty { s.title = Parse.oneLine(b.str("text")) }
                try out.say(isUser ? .prompt : .reply, "\(id):\(i)", b.str("text"), ts: ts, line: line)
            case "thinking": try out.say(.thinking, "\(id):\(i)", b.str("thinking"), ts: ts, line: line)
            case "tool_use": try out.call(b.str("id"), b.str("name"), b.obj("input"), ts: ts, line: line)
            case "tool_result":
                try out.finish(
                    callID: b.str("tool_use_id"), ts: ts, error: b["is_error"] as? Bool == true, result: Parse.text(b["content"]),
                    line: line)
            default: break
            }
        }
        let u = m.obj("metrics")
        let model = m.obj("modelInfo").str("id")
        if !model.isEmpty { s.model = model }
        guard !isUser, !u.isEmpty else { return }
        // Here cached tokens are counted inside the input.
        let write = u.int("cacheWriteTokens")
        let read = u.int("cacheReadTokens")
        let input = max(0, u.int("inputTokens") - write - read)
        let output = u.int("outputTokens")
        s.contextTokens = u.int("inputTokens") + output
        try out.usage(
            id: "\(out.file.nativeID):\(id)", ts: ts, model: s.model, input: input, write: write, read: read, output: output, thinking: 0,
            cost: (u["cost"] as? NSNumber)?.doubleValue
                ?? Pricing.cost(model: s.model, input: input, write5m: write, write1h: 0, read: read, output: output))
    }
}

// MARK: - Aider

/// Aider keeps one Markdown file in each project, with every chat in it. There is no list of those projects,
/// so it is looked for where other agents have worked and in the home folder.
final class AiderAdapter: TranscriptAdapter, @unchecked Sendable {
    static let file = "/.aider.chat.history.md"
    let folders: @Sendable () -> [String]
    /// For each file, when it last changed and how long each of its chats is.
    private var known: [String: (stamp: Int64, sizes: [Int64])] = [:]
    /// The file being read, as its chats are asked for one after another.
    private var last: (path: String, stamp: Int64, text: String)?
    init(folders: @escaping @Sendable () -> [String]) { self.folders = folders }
    var savesText: Bool { true }

    private func text(_ path: String) throws -> String {
        let stamp = changed(path)
        if let l = last, l.path == path, l.stamp == stamp { return l.text }
        let t = try String(contentsOfFile: path, encoding: .utf8)
        last = (path, stamp, t)
        return t
    }
    private func sizes(_ path: String) -> [Int64] {
        guard FileManager.default.fileExists(atPath: path) else { return [] }
        let stamp = changed(path)
        if let k = known[path], k.stamp == stamp { return k.sizes }
        guard let t = try? text(path) else { return [] }
        known[path] = (stamp, Self.chats(t).map { Int64($0.utf8.count) })
        return known[path]!.sizes
    }

    func discover() -> [SourceFile] {
        // macOS asks the user before an app looks into these.
        let guarded =
            ["Desktop", "Documents", "Downloads", "Library", "Movies", "Music", "Pictures"].map { home + "/" + $0 } + ["/Volumes"]
        last = nil
        return Set(folders() + [home]).filter { d in !guarded.contains { d == $0 || d.hasPrefix($0 + "/") } }.sorted().flatMap {
            d -> [SourceFile] in
            sizes(d + Self.file).indices.map {
                SourceFile(client: .aider, path: "\(d)\(Self.file)#\($0)", nativeID: "\((d + Self.file).hashValueForever)-\($0)")
            }
        }
    }
    private static func place(_ f: SourceFile) -> (path: String, chat: Int) {
        let i = f.path.lastIndex(of: "#")!
        return (String(f.path[..<i]), Int(f.path[f.path.index(after: i)...]) ?? 0)
    }
    /// Only the last chat can still grow, so the others are not read again for it.
    func revision(_ f: SourceFile) -> Int64? {
        let p = Self.place(f)
        let all = sizes(p.path)
        return p.chat < all.count - 1 ? all[p.chat] : changed(p.path)
    }

    private static func chats(_ text: String) -> [Substring] {
        let mark = "# aider chat started at "
        var out: [Substring] = []
        var from: Substring.Index?
        var at = text.startIndex
        while let r = text.range(of: mark, range: at..<text.endIndex) {
            at = r.upperBound
            guard r.lowerBound == text.startIndex || text[text.index(before: r.lowerBound)] == "\n" else { continue }
            if let from { out.append(text[from..<r.lowerBound]) }
            from = r.lowerBound
        }
        if let from { out.append(text[from...]) }
        return out
    }

    func records(_ f: SourceFile) throws -> [JSON] {
        let p = Self.place(f)
        let all = Self.chats(try text(p.path))
        guard all.indices.contains(p.chat) else { return [] }
        let started = all[p.chat].prefix { $0 != "\n" }.dropFirst(24).trimmingCharacters(in: .whitespaces)
        let format = DateFormatter()
        (format.locale, format.dateFormat) = (Locale(identifier: "en_US_POSIX"), "yyyy-MM-dd HH:mm:ss")
        guard let start = format.date(from: started)?.timeIntervalSince1970 else { return [] }
        var out: [JSON] = [["about": (p.path as NSString).deletingLastPathComponent, "start": start]]
        var lines: [String] = []
        var role = ""
        func flush() {
            if !lines.joined().trimmingCharacters(in: .whitespaces).isEmpty {
                out.append(["role": role, "text": lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)])
            }
            lines = []
        }
        for l in all[p.chat].split(separator: "\n", omittingEmptySubsequences: false).dropFirst() {
            let (r, t) = l.hasPrefix("#### ") ? ("prompt", l.dropFirst(5)) : l.hasPrefix("> ") ? ("tool", l.dropFirst(2)) : ("reply", l)
            // A blank line belongs to whatever it is in.
            if r != role, !(r == "reply" && t.trimmingCharacters(in: .whitespaces).isEmpty) {
                flush()
                role = r
            }
            lines.append(r == "reply" ? String(t) : t.trimmingCharacters(in: .whitespaces))
        }
        flush()
        // Only the last chat can still be going on.
        if p.chat == all.count - 1 { out.append(["end": Double(changed(p.path)) / 1000]) }
        return out
    }

    func parse(_ o: JSON, line: LineScanner.Line, state s: inout FileState, out: Writer) throws {
        if o["about"] != nil {
            s.cwd = o.str("about")
            s.touch((o["start"] as? Double) ?? 0)
            return
        }
        if let end = o["end"] as? Double {
            s.touch(end)
            return
        }
        // Only the start of a chat has a time, so the rest keeps its order from there.
        let ts = s.started + Double(line.offset) / 1000
        let id = "\(line.offset)"
        let text = o.str("text")
        s.touch(ts)
        switch o.str("role") {
        case "prompt":
            if s.title.isEmpty { s.title = Parse.oneLine(text) }
            try out.say(.prompt, id, text, ts: ts, line: line)
        case "reply": try out.say(.reply, id, text, ts: ts, line: line)
        default:
            for (n, l) in text.split(separator: "\n").map(String.init).enumerated() {
                if let m = l.firstMatch(of: #/^(?:Main model|Model): (\S+)/#) { s.model = String(m.1) }
                if let m = l.firstMatch(of: #/^Applied edit to (.+)$/#) {
                    try out.call("\(id):\(n)", "edit", ["file_path": String(m.1)], ts: ts, line: line)
                    try out.finish(callID: "\(id):\(n)", ts: ts, error: false, result: "", line: line)
                }
                guard l.hasPrefix("Tokens: ") else { continue }
                func count(_ what: String) -> Int {
                    guard let r = l.range(of: " " + what), let w = l[..<r.lowerBound].split(separator: " ").last else { return 0 }
                    return Int(
                        (Double(w.filter { $0.isNumber || $0 == "." }) ?? 0) * (w.hasSuffix("k") ? 1000 : w.hasSuffix("M") ? 1e6 : 1))
                }
                let input = count("sent")
                let write = count("cache write")
                let read = count("cache hit")
                let output = count("received")
                let cost = l.firstMatch(of: #/Cost: \$([0-9.]+) message/#).flatMap { Double($0.1) }
                s.contextTokens = input + write + read + output
                try out.usage(
                    id: "\(out.file.nativeID):\(id):\(n)", ts: ts, model: s.model, input: input, write: write, read: read, output: output,
                    thinking: 0, cost: cost)
            }
        }
    }
}

// MARK: - OpenCode

/// OpenCode keeps every session in one database, which is only read here. Its first design had the tables
/// session, message and part; the second has session_v2, session_message and session_part.
final class OpenCodeAdapter: TranscriptAdapter, @unchecked Sendable {
    private let root: String
    /// For each database, when its files last changed and when each of its sessions did.
    private var known: [String: (stamp: [Int64], sessions: [String: (parent: String, revision: Int64)])] = [:]
    init(root: String? = nil) {
        let e = ProcessInfo.processInfo.environment
        self.root = root ?? e["OPENCODE_DATA_DIR"] ?? (e["XDG_DATA_HOME"] ?? home + "/.local/share") + "/opencode"
    }
    var savesText: Bool { true }

    private static func place(_ path: String) -> (db: String, session: String) {
        let i = path.lastIndex(of: "#")!
        return (String(path[..<i]), String(path[path.index(after: i)...]))
    }
    private func open(_ path: String) throws -> DatabaseQueue {
        var c = Configuration()
        c.readonly = true
        c.busyMode = .timeout(1)
        do { return try DatabaseQueue(path: path, configuration: c) } catch {
            // Without its side files such a database can't be shared, but then nothing is writing to it either.
            guard (try? FileManager.default.attributesOfItem(atPath: path + "-wal")[.size] as? Int) ?? 0 == 0,
                let p = path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed)
            else { throw error }
            return try DatabaseQueue(path: "file:\(p)?immutable=1", configuration: c)
        }
    }

    private func look(_ db: String) -> [String: (parent: String, revision: Int64)] {
        let stamp = [changed(db), changed(db + "-wal")]
        if let k = known[db], k.stamp == stamp { return k.sessions }
        guard let q = try? open(db),
            let found = try? q.read({ d -> [String: (parent: String, revision: Int64)] in
                var out: [String: (parent: String, revision: Int64)] = [:]
                // The later design last, so a session that was moved over is read from there.
                for (sessions, parts) in [("session", "part"), ("session_v2", "session_part")]
                where try d.tableExists(sessions) && d.tableExists(parts) {
                    let messages = sessions == "session" ? "message" : "session_message"
                    let recent = Int64(Date().timeIntervalSince1970 * 1000) - 86_400_000
                    for r in try Row.fetchAll(
                        d,
                        sql: """
                            SELECT s.id, COALESCE(s.parent_id, '') p, CASE WHEN s.time_updated > ? THEN MAX(s.time_updated,
                              COALESCE((SELECT MAX(time_updated) FROM \(messages) WHERE session_id = s.id), 0), COALESCE((SELECT MAX(time_updated) FROM \(parts) WHERE session_id = s.id), 0)) ELSE s.time_updated END u
                            FROM \(sessions) s
                            """, arguments: [recent])
                    { out[r["id"]] = (r["p"], r["u"]) }
                }
                return out
            })
        else { return known[db]?.sessions ?? [:] }
        known[db] = (stamp, found)
        return found
    }

    func discover() -> [SourceFile] {
        children(root).filter { name($0).hasPrefix("opencode") && $0.hasSuffix(".db") }.flatMap { db -> [SourceFile] in
            let all = look(db)
            return all.map { id, s in
                var top = id
                var steps = 0
                while let p = all[top]?.parent, !p.isEmpty, all[p] != nil, steps < 20 {
                    top = p
                    steps += 1
                }
                return SourceFile(
                    client: .openCode, path: db + "#" + id, nativeID: top, agent: top == id ? "" : id,
                    agentType: top == id ? "" : "Subagent")
            }
        }
    }
    func revision(_ f: SourceFile) -> Int64? {
        let p = Self.place(f.path)
        return look(p.db)[p.session]?.revision ?? 0
    }

    func records(_ f: SourceFile) throws -> [JSON] {
        let p = Self.place(f.path)
        func json(_ r: Row, _ column: String = "data") -> JSON {
            (try? JSONSerialization.jsonObject(with: Data((r[column] as String? ?? "").utf8))) as? JSON ?? [:]
        }
        return try open(p.db).read { d in
            func about(_ table: String) throws -> JSON? {
                try Row.fetchOne(d, sql: "SELECT * FROM \(table) WHERE id = ?", arguments: [p.session]).map {
                    [
                        "about": [
                            "cwd": $0["directory"] as String? ?? "", "title": $0["title"] as String? ?? "",
                            "version": $0["version"] as String? ?? "",
                        ], "ts": $0["time_created"] as Int64? ?? 0,
                    ]
                }
            }
            if try d.tableExists("session_v2"), try d.tableExists("session_message"), let a = try about("session_v2") {
                var parts: [String: [JSON]] = [:]
                if try d.tableExists("session_part") {
                    for r in try Row.fetchAll(
                        d, sql: "SELECT message_id, data FROM session_part WHERE session_id = ? ORDER BY message_id, ordinal",
                        arguments: [p.session])
                    { parts[r["message_id"], default: []].append(json(r)) }
                }
                let rows = try Row.fetchAll(
                    d, sql: "SELECT id, type, data FROM session_message WHERE session_id = ? ORDER BY seq", arguments: [p.session])
                return [a]
                    + rows.map { r in
                        var m = json(r)
                        let id: String = r["id"]
                        (m["id"], m["type"]) = (id, r["type"] as String)
                        if m.list("content").isEmpty, let c = parts[id] { m["content"] = c }
                        return m
                    }
            }
            guard try d.tableExists("session"), try d.tableExists("message"), try d.tableExists("part"), let a = try about("session") else {
                return []
            }
            var parts: [String: [JSON]] = [:]
            for r in try Row.fetchAll(
                d, sql: "SELECT message_id, data FROM part WHERE session_id = ? ORDER BY message_id, id", arguments: [p.session])
            { parts[r["message_id"], default: []].append(json(r)) }
            return [a]
                + (try Row.fetchAll(
                    d, sql: "SELECT id, data FROM message WHERE session_id = ? ORDER BY time_created, id", arguments: [p.session])).map {
                    r in
                    let m = json(r)
                    let id: String = r["id"]
                    let mine = parts[id] ?? []
                    // Written as the later design has it.
                    var n: JSON = [
                        "id": id, "type": m.str("role"), "time": m.obj("time"), "cost": m["cost"] ?? NSNull(), "tokens": m.obj("tokens"),
                        "model": ["id": m.str("modelID")],
                    ]
                    if m.str("role") == "user" {
                        n["text"] = mine.filter { $0.str("type") == "text" && $0["synthetic"] as? Bool != true }.map { $0.str("text") }
                            .joined(separator: "\n")
                    } else {
                        n["content"] = mine.map { q -> JSON in
                            guard q.str("type") == "tool" else { return q }
                            var state = q.obj("state")
                            if state["output"] is String { state["content"] = [["type": "text", "text": state.str("output")]] }
                            if state["error"] is String { state["error"] = ["message": state.str("error")] }
                            let t = state.obj("time")
                            return [
                                "type": "tool", "id": q.str("callID"), "name": q.str("tool"), "state": state,
                                "time": ["created": t["start"] ?? NSNull(), "completed": t["end"] ?? NSNull()],
                            ]
                        }
                        if !m.obj("error").isEmpty {
                            n["error"] = [
                                "message": m.obj("error").obj("data").str("message").isEmpty
                                    ? m.obj("error").str("name") : m.obj("error").obj("data").str("message")
                            ]
                        }
                    }
                    return n
                }
        }
    }

    func parse(_ o: JSON, line: LineScanner.Line, state s: inout FileState, out: Writer) throws {
        if o["about"] != nil {
            let a = o.obj("about")
            (s.cwd, s.title, s.version) = (a.str("cwd"), Parse.oneLine(a.str("title")), a.str("version"))
            if let t = seconds(o["ts"]) { s.touch(t) }
            return
        }
        let time = o.obj("time")
        let ts = seconds(time["created"]) ?? s.last
        let id = o.str("id")
        s.touch(ts)
        if let end = seconds(time["completed"]) { s.touch(end) }
        switch o.str("type") {
        case "user":
            if s.title.isEmpty { s.title = Parse.oneLine(o.str("text")) }
            try out.say(.prompt, id, o.str("text"), ts: ts, line: line)
        case "shell":
            try out.call(id, "shell", ["command": o.str("command")], ts: ts, line: line)
            guard let end = seconds(time["completed"]) else { return }
            try out.finish(callID: id, ts: end, error: o.int("exit") != 0, result: Parse.text(o["output"]), line: line)
        case "assistant":
            if !o.obj("model").str("id").isEmpty { s.model = o.obj("model").str("id") }
            for (i, c) in o.list("content").enumerated() {
                switch c.str("type") {
                case "text": try out.say(.reply, "\(id):\(i)", c.str("text"), ts: ts, line: line)
                case "reasoning": try out.say(.thinking, "\(id):\(i)", c.str("text"), ts: ts, line: line)
                case "tool":
                    let state = c.obj("state")
                    let t = c.obj("time")
                    let from = seconds(t["ran"]) ?? seconds(t["created"]) ?? ts
                    let status = state.str("status")
                    try out.call(c.str("id"), c.str("name"), state.obj("input"), ts: from, line: line)
                    guard status == "completed" || status == "error" else { continue }
                    try out.finish(
                        callID: c.str("id"), ts: seconds(t["completed"]) ?? from, error: status == "error",
                        result: status == "error" ? state.obj("error").str("message") : Parse.text(state["content"]), line: line)
                default: break
                }
            }
            if !o.obj("error").str("message").isEmpty {
                try out.say(.error, id, o.obj("error").str("message"), ts: ts, status: "error", line: line)
            }
            try usage(o, ts, &s, out)
        case "compaction":
            guard o["status"] == nil || o.str("status") == "completed" else { return }
            s.compactions += 1
            try out.event(
                .compaction, ts: ts, title: "Context compacted", preview: o.str("summary"), callID: "compaction:" + id, line: line)
            try usage(o, ts, &s, out)
        default: break
        }
    }

    private func usage(_ o: JSON, _ ts: Double, _ s: inout FileState, _ out: Writer) throws {
        let t = o.obj("tokens")
        let read = t.obj("cache").int("read")
        let write = t.obj("cache").int("write")
        let input = t.int("input")
        let thinking = t.int("reasoning")
        let output = t.int("output") + thinking
        guard input + read + write + output > 0 else { return }
        if o.str("type") == "assistant" { s.contextTokens = input + read + write + output }
        // It records nothing to pay when a plan covers the request; the list price is shown like for other agents.
        let own = (o["cost"] as? NSNumber)?.doubleValue ?? 0
        try out.usage(
            // A fork copies each message under a new id, with its time and tokens.
            id: "\(ts):\(s.model):\(input):\(read):\(write):\(output)", ts: ts, model: s.model, input: input, write: write, read: read,
            output: output, thinking: thinking,
            cost: own > 0 ? own : Pricing.cost(model: s.model, input: input, write5m: write, write1h: 0, read: read, output: output))
    }
}
