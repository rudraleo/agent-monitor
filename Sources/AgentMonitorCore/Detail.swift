import Foundation

/// The full record behind an event, read back from the agent's own file.
public struct EventDetail: Sendable {
    public var input: String
    public var output: String
    /// False when the agent has deleted its transcript and only a shortened copy remains.
    public var isComplete: Bool

    /// Reads the agent's own file. `Store.detail` also falls back to the saved copy.
    static func load(_ e: EventRow) -> EventDetail {
        let source = record(e.path, e.offset, e.length)
        let result = e.resultLength > 0 ? record(e.path, e.resultOffset, e.resultLength) : nil
        var input = e.preview
        var output = e.result
        if let source { input = extract(source, for: e) ?? input }
        if let result { output = extractResult(result) ?? output }
        return EventDetail(
            input: input, output: output, isComplete: source != nil && (e.resultLength == 0 || result != nil))
    }

    private static func record(_ path: String, _ off: Int64, _ len: Int64) -> JSON? {
        len == 0
            ? nil
            : LineScanner.read(path: path, offset: off, length: len)
                .flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? JSON }
    }

    /// Lays out a tool's saved arguments; text that is not whole JSON is left as it is.
    static func readable(_ preview: String) -> String {
        guard let o = try? JSONSerialization.jsonObject(with: Data(preview.utf8)) else { return preview }
        return pretty(o)
    }

    static func pretty(_ any: Any) -> String {
        guard JSONSerialization.isValidJSONObject(any),
            let d = try? JSONSerialization.data(
                withJSONObject: any, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        else { return any as? String ?? "" }
        return String(decoding: d, as: UTF8.self)
    }

    private static func extract(_ o: JSON, for e: EventRow) -> String? {
        if e.kind == .tool {
            if o["input"] is JSON { return pretty(o.obj("input")) }
            for b in o.obj("message").list("content") where b.str("type").hasSuffix("tool_use") {
                return pretty(b.obj("input"))
            }
            let raw = o.obj("params").obj("update").obj("rawInput")
            if !raw.isEmpty { return pretty(raw) }
            // Codex writes its arguments as JSON inside a string.
            let p = o.obj("payload")
            let text = p.str("arguments").isEmpty ? p.str("input") : p.str("arguments")
            if !text.isEmpty { return readable(text) }
            // Antigravity batches calls; match this one by its preview.
            return o.list("tool_calls").first { e.preview.hasPrefix(String(Redact.text(Parse.compact($0.obj("args"))).prefix(200))) }
                .map { pretty($0.obj("args")) }
        }
        if [.hook, .compaction, .error].contains(e.kind) {
            // Their previews are put together in different ways, so use the one that matches.
            let a = o.obj("attachment")
            let hook = [a.str("command"), a.str("stdout"), a.str("stderr")].filter { !$0.isEmpty }.joined(separator: "\n")
            return [hook, o.str("content"), Parse.text(o["error"])].first {
                !$0.isEmpty && Redact.text($0).hasPrefix(e.preview.prefix(200))
            }
        }
        let p = o.obj("payload")
        if !p.isEmpty {
            let t = [p.str("message"), Parse.messageText(p["content"]), p.list("summary").map { $0.str("text") }.joined(separator: "\n\n")]
            return t.first { !$0.isEmpty }
        }
        let content = o.obj("message")["content"]
        if let s = content as? String { return s }
        if let blocks = content as? [JSON] {
            let key = e.kind == .thinking ? "thinking" : "text"
            let t = blocks.map { $0.str(key) }.filter { !$0.isEmpty }.joined(separator: "\n\n")
            return t.isEmpty ? nil : t
        }
        let update = o.obj("params").obj("update").obj("content").str("text")
        if !update.isEmpty { return update }
        if e.kind == .thinking, !o.str("thinking").isEmpty { return o.str("thinking") }
        if !o.str("content").isEmpty {
            return AntigravityAdapter.request(o.str("content"))
        }
        return nil
    }

    private static func extractResult(_ o: JSON) -> String? {
        for b in o.obj("message").list("content") where b.str("type") == "tool_result" {
            return Parse.text(b["content"])
        }
        if o["payload"] is JSON { return CodexAdapter.output(o.obj("payload")["output"]).0 }
        let u = o.obj("params").obj("update")
        if !u.isEmpty {
            let t = Parse.text(u["content"])
            return t.isEmpty ? pretty(u["rawOutput"] ?? "") : t
        }
        let t = o.str("error").isEmpty ? o.str("content") : o.str("error")
        return t.isEmpty ? nil : t
    }
}
