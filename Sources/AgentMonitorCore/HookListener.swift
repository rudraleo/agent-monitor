import Darwin
import Foundation

/// An agent has stopped to ask its user something.
public struct AttentionRequest: Sendable, Equatable {
    public var session: String
    public var type: String
    public var message: String
    public var at: Date

    static let types: Set = ["permission_prompt", "elicitation_dialog", "elicitation_url_dialog", "agent_needs_input"]

    public init(session: String, type: String, message: String, at: Date) {
        (self.session, self.type, self.message, self.at) = (session, type, String(Redact.text(message).prefix(300)), at)
    }

    /// Whether this is the same request again: Grok reports one twice when its own hook and Claude Code's are both set up.
    public func repeats(_ other: AttentionRequest?) -> Bool {
        guard let other else { return false }
        return session == other.session && type == other.type && message == other.message && abs(at.timeIntervalSince(other.at)) < 3
    }
}

/// An agent began a turn, or its turn ended.
public struct TurnReport: Sendable, Equatable {
    public var session: String
    public var isWorking: Bool
    public var at: Date
}

/// What an agent's hook reported. Prompts and replies that come with an event are dropped here.
public enum HookEvent: Sendable, Equatable {
    case attention(AttentionRequest)
    case turn(TurnReport)
    /// From Claude Code's status line.
    case limits([PlanLimit])

    /// A command may name its agent on a line before the JSON. Without one it is Claude Code's,
    /// or Grok's, which also runs the hooks in Claude Code's settings.
    init?(_ data: Data, now: Date = Date()) {
        var json = data
        var client = AgentClient.claudeCode
        if data.first != UInt8(ascii: "{"), let end = data.firstIndex(of: 10) {
            guard let c = AgentClient(rawValue: String(decoding: data[..<end], as: UTF8.self)) else { return nil }
            (client, json) = (c, data[data.index(after: end)...])
        }
        guard let o = (try? JSONSerialization.jsonObject(with: json)) as? JSON else { return nil }
        if o["hookEventName"] != nil { client = .grokCLI }
        if o["rate_limits"] != nil, o["hook_event_name"] == nil {
            let l = PlanLimit.claude(o, now: now)
            guard client == .claudeCode, !l.isEmpty else { return nil }
            self = .limits(l)
            return
        }
        let id = o.str("session_id").isEmpty ? o.str("sessionId") : o.str("session_id")
        guard !id.isEmpty else { return nil }
        let session = "\(client.rawValue):\(id)"
        let event = o.str("hook_event_name")
        let kind = o.str("notification_type")

        if event == "Notification", AttentionRequest.types.contains(kind) {
            self = .attention(AttentionRequest(session: session, type: kind, message: o.str("message"), at: now))
        } else if event == "PermissionRequest", client == .codex {
            let why = o.obj("tool_input").str("description")
            self = .attention(
                AttentionRequest(
                    session: session, type: "permission_prompt",
                    message: why.isEmpty ? "Codex asks to use \(ToolName.short(o.str("tool_name")))" : why, at: now))
        } else {
            // Claude Code keeps its own list of who is busy, and a subagent's turn is not the session's.
            guard client != .claudeCode, o.str("agent_id").isEmpty, o.str("agent_type").isEmpty else { return nil }
            switch event {
            case "UserPromptSubmit": self = .turn(TurnReport(session: session, isWorking: true, at: now))
            case "Stop", "StopFailure", "Interrupt": self = .turn(TurnReport(session: session, isWorking: false, at: now))
            case "Notification" where kind == "idle_prompt": self = .turn(TurnReport(session: session, isWorking: false, at: now))
            default: return nil
            }
        }
    }
}

/// Receives agents' hook events on a Unix socket only this user can open.
/// Messages are informational: they can raise an alert or set a status and nothing else.
public final class HookListener: @unchecked Sendable {
    public static var defaultPath: String {
        Store.defaultURL.deletingLastPathComponent().appendingPathComponent("hooks.sock").path
    }

    /// Whether the running app takes messages from agents.
    public static func answers(path: String = HookListener.defaultPath) -> Bool {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else { return false }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        let probe = socket(AF_UNIX, SOCK_STREAM, 0)
        defer { close(probe) }
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(probe, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        } == 0
    }

    private let fd: Int32
    private let path: String
    private let source: DispatchSourceRead

    public convenience init(path: String = HookListener.defaultPath, onEvent: @escaping @Sendable (HookEvent) -> Void) throws {
        // Each message is read on its own, so one that never ends doesn't hold up the others.
        try self.init(path: path, readers: DispatchQueue(label: "hooks.read", qos: .utility, attributes: .concurrent), onEvent: onEvent)
    }

    init(path: String, readers: DispatchQueue, onEvent: @escaping @Sendable (HookEvent) -> Void) throws {
        func fail(_ code: Int32 = errno) -> POSIXError { POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else { throw fail(ENAMETOOLONG) }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        func withAddress(_ call: (UnsafePointer<sockaddr>, socklen_t) -> Int32) -> Int32 {
            withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    call($0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
        }

        // A socket that answers belongs to another running copy; one that does not is left over.
        let probe = socket(AF_UNIX, SOCK_STREAM, 0)
        let taken = withAddress { connect(probe, $0, $1) } == 0
        close(probe)
        if taken { throw fail(EADDRINUSE) }
        unlink(path)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw fail() }
        guard withAddress({ bind(fd, $0, $1) }) == 0, chmod(path, 0o600) == 0, listen(fd, 16) == 0 else {
            let e = fail()
            close(fd)
            throw e
        }
        self.fd = fd
        self.path = path
        source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: DispatchQueue(label: "hooks", qos: .utility))
        let free = DispatchSemaphore(value: 16)
        source.setEventHandler {
            let client = accept(fd, nil, nil)
            guard client >= 0 else { return }
            guard free.wait(timeout: .now() + 2) == .success else {
                close(client)
                return
            }
            let arrived = Date()
            readers.async {
                defer {
                    close(client)
                    free.signal()
                }
                // The time counts from here. A busy Mac may start this late, and the message is still there to read.
                if let e = HookEvent(Self.message(client, until: Date() + 2), now: arrived) { onEvent(e) }
            }
        }
        source.setCancelHandler { close(fd) }
        source.resume()
    }

    /// Whether the message, which may begin with the agent's name on a line of its own, is all there.
    private static func isWhole(_ data: Data) -> Bool {
        guard data.last(where: { ![9, 10, 13, 32].contains($0) }) == UInt8(ascii: "}"), let start = data.firstIndex(of: UInt8(ascii: "{"))
        else { return false }
        return (try? JSONSerialization.jsonObject(with: data[start...])) != nil
    }

    private static func message(_ client: Int32, until end: Date) -> Data {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 16384)
        while data.count < 1 << 20 {
            let left = end.timeIntervalSinceNow
            guard left > 0 else { break }
            var limit = timeval(tv_sec: Int(left), tv_usec: Int32(left.truncatingRemainder(dividingBy: 1) * 1e6) + 1)
            setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
            let n = read(client, &buffer, buffer.count)
            if n <= 0 { break }
            data.append(contentsOf: buffer[0..<n])
            // Not every sender says that it is done, and the agent may be waiting for it.
            if isWhole(data) { break }
        }
        return data
    }

    public func stop() {
        source.cancel()
        unlink(path)
    }
    deinit { stop() }
}
