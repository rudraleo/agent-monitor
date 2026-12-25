import Darwin
import Foundation

/// An agent has stopped to ask its user something.
public struct AttentionRequest: Sendable, Equatable {
    public var session: String
    public var type: String
    public var message: String
    public var at: Date

    static let types: Set = ["permission_prompt", "elicitation_dialog", "elicitation_url_dialog", "agent_needs_input"]

    /// Nil for anything that is not a request for the user.
    init?(json data: Data, now: Date = Date()) {
        guard let o = (try? JSONSerialization.jsonObject(with: data)) as? JSON,
            o.str("hook_event_name") == "Notification", Self.types.contains(o.str("notification_type")),
            !o.str("session_id").isEmpty
        else { return nil }
        session = "claudeCode:" + o.str("session_id")
        type = o.str("notification_type")
        message = String(o.str("message").prefix(300))
        at = now
    }
}

/// Receives Claude Code hook events on a Unix socket only this user can open.
/// Messages are informational: they can raise an alert and nothing else.
public final class HookListener: @unchecked Sendable {
    public static var defaultPath: String {
        Store.defaultURL.deletingLastPathComponent().appendingPathComponent("hooks.sock").path
    }

    private let fd: Int32
    private let path: String
    private let source: DispatchSourceRead

    public init(path: String = HookListener.defaultPath, onRequest: @escaping @Sendable (AttentionRequest) -> Void) throws {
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
        source.setEventHandler {
            let client = accept(fd, nil, nil)
            guard client >= 0 else { return }
            defer { close(client) }
            var limit = timeval(tv_sec: 2, tv_usec: 0)
            setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 16384)
            while data.count < 1 << 20 {
                let n = read(client, &buffer, buffer.count)
                if n <= 0 { break }
                data.append(contentsOf: buffer[0..<n])
            }
            if let r = AttentionRequest(json: data) { onRequest(r) }
        }
        source.setCancelHandler { close(fd) }
        source.resume()
    }

    public func stop() {
        source.cancel()
        unlink(path)
    }
    deinit { stop() }
}
