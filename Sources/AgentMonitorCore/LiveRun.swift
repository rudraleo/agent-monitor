import Foundation

/// A Claude Code conversation run by this app instead of a terminal. Claude Code asks
/// before it does anything its permission mode doesn't already allow, and waits for `answer`.
public final class LiveRun: @unchecked Sendable {
    public struct Question: Identifiable, Sendable, Equatable {
        public let id: String, tool: String, detail: String
    }
    public enum Event: Sendable {
        case started(session: String)
        /// More of the reply being written.
        case text(String)
        case thinking
        case tool(name: String, title: String)
        case toolFailed(String)
        case asks(Question)
        /// It no longer needs an answer to this question.
        case withdrawn(String)
        case turnDone(cost: Double?, problem: String?)
        case ended(problem: String?)
    }

    private let process = Process(), input = Pipe(), lock = NSLock()
    private var asked: [String: JSON] = [:]
    private var errors = Data()
    private let onEvent: @Sendable (Event) -> Void

    public init(_ l: AgentLaunch, tools: AgentTools = AgentTools(), onEvent: @escaping @Sendable (Event) -> Void) throws {
        self.onEvent = onEvent
        guard l.client == .claudeCode else { throw ToolError("Only Claude Code can run inside the app.") }
        guard let path = tools.path(.claude) else { throw ToolError("The claude command is not installed.") }
        try l.check()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments =
            [
                "-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose", "--include-partial-messages",
                "--permission-prompt-tool", "stdio",
            ]
            + l.options + (l.resume.map { ["--resume", $0] } ?? [])
        process.currentDirectoryURL = URL(fileURLWithPath: l.folder)
        var env = ProcessInfo.processInfo.environment
        env["PATH"] =
            AgentTools.folders(AgentMonitorCore.home).joined(separator: ":") + ":" + (env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin")
        // Left over when the app itself was started from a Claude Code session.
        for k in env.keys where k.hasPrefix("CLAUDE") && k != "CLAUDE_CONFIG_DIR" { env[k] = nil }
        process.environment = env
        let out = Pipe()
        let err = Pipe()
        process.standardInput = input
        process.standardOutput = out
        process.standardError = err
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        try process.run()
        let group = DispatchGroup()
        DispatchQueue.global(qos: .userInitiated).async(group: group) { [self] in
            var buffer = Data()
            while case let d = out.fileHandleForReading.availableData, !d.isEmpty {
                buffer.append(d)
                while let nl = buffer.firstIndex(of: 10) {
                    if let o = (try? JSONSerialization.jsonObject(with: buffer[buffer.startIndex..<nl])) as? JSON { received(o) }
                    buffer.removeSubrange(buffer.startIndex...nl)
                }
            }
        }
        DispatchQueue.global(qos: .utility).async(group: group) { [self] in errors = err.fileHandleForReading.readDataToEndOfFile() }
        group.notify(queue: .global()) { [self] in
            process.waitUntilExit()
            let why = String(decoding: errors.suffix(600), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            onEvent(
                .ended(
                    problem: process.terminationStatus == 0 || process.terminationReason == .uncaughtSignal
                        ? nil : why.isEmpty ? "Claude Code stopped with error \(process.terminationStatus)." : why))
        }
    }

    public func send(_ text: String) { write(["type": "user", "message": ["role": "user", "content": text]]) }

    public func answer(_ q: Question, allow: Bool) {
        guard let input = lock.withLock({ asked.removeValue(forKey: q.id) }) else { return }
        let r: JSON = allow ? ["behavior": "allow", "updatedInput": input] : ["behavior": "deny", "message": "The user said no to this."]
        write(["type": "control_response", "response": ["subtype": "success", "request_id": q.id, "response": r] as JSON])
    }

    /// Stops the current reply but keeps the conversation open.
    public func interrupt() {
        write(["type": "control_request", "request_id": UUID().uuidString, "request": ["subtype": "interrupt"]])
    }

    /// Ends the conversation. It can be resumed later like any other session.
    public func stop() {
        try? input.fileHandleForWriting.close()
        let p = process
        DispatchQueue.global().asyncAfter(deadline: .now() + 5) { if p.isRunning { p.terminate() } }
    }

    private func write(_ o: JSON) {
        guard process.isRunning, let d = try? JSONSerialization.data(withJSONObject: o) else { return }
        lock.withLock { try? input.fileHandleForWriting.write(contentsOf: d + [10]) }
    }

    private func received(_ o: JSON) {
        switch o.str("type") {
        case "system": if o.str("subtype") == "init" { onEvent(.started(session: o.str("session_id"))) }
        case "stream_event" where o["parent_tool_use_id"] == nil || o["parent_tool_use_id"] is NSNull:
            let e = o.obj("event")
            let d = e.obj("delta")
            if d.str("type") == "text_delta" { onEvent(.text(d.str("text"))) }
            if e.obj("content_block").str("type") == "thinking" { onEvent(.thinking) }
            // Two pieces of text in one turn are separate paragraphs.
            if e.str("type") == "content_block_start", e.obj("content_block").str("type") == "text" { onEvent(.text("\n\n")) }
        case "assistant":
            for b in o.obj("message").list("content") where b.str("type").hasSuffix("tool_use") {
                onEvent(.tool(name: b.str("name"), title: Parse.toolTitle(b.obj("input"))))
            }
        case "user":
            for b in o.obj("message").list("content") where b.bool("is_error") {
                onEvent(.toolFailed(Parse.oneLine(Parse.text(b["content"]))))
            }
        case "control_request":
            let r = o.obj("request")
            let id = o.str("request_id")
            guard r.str("subtype") == "can_use_tool" else {
                return write([
                    "type": "control_response", "response": ["subtype": "error", "request_id": id, "error": "Not supported here."],
                ])
            }
            lock.withLock { asked[id] = r.obj("input") }
            onEvent(.asks(Question(id: id, tool: r.str("tool_name"), detail: EventDetail.pretty(r.obj("input")))))
        case "control_cancel_request":
            let id = o.str("request_id")
            lock.withLock { asked[id] = nil }
            onEvent(.withdrawn(id))
        case "result":
            let why =
                o.bool("is_error")
                ? (o.str("result").isEmpty ? (o["errors"] as? [String])?.joined(separator: "\n") ?? "The turn failed." : o.str("result"))
                : nil
            onEvent(.turnDone(cost: (o["total_cost_usd"] as? NSNumber)?.doubleValue, problem: why))
        default: break
        }
    }
}
