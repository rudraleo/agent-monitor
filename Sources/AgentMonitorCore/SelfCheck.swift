import Foundation
import GRDB

/// Whether everything the app relies on works, in words that can be passed on: no names, folders or text.
public struct SelfCheck: Sendable {
    public struct Line: Identifiable, Sendable, Hashable {
        public enum State: String, Sendable {
            case good = "OK"
            case note = "Note"
            case bad = "Problem"
        }
        public var id: String { name }
        public var name: String
        public var state: State
        public var text: String
        public init(_ name: String, _ state: State, _ text: String) { (self.name, self.state, self.text) = (name, state, text) }
    }
    public var app: [Line] = []
    public var agents: [Line] = []

    public func report(appVersion: String) -> String {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        func lines(_ l: [Line]) -> String { l.map { "- \($0.name): \($0.state.rawValue). \($0.text)" }.joined(separator: "\n") }
        return
            "Agent Monitor \(appVersion), macOS \(v.majorVersion).\(v.minorVersion).\(v.patchVersion)\n\nApp\n\(lines(app))\n\nAgents\n\(agents.isEmpty ? "None found" : lines(agents))\n"
    }

    /// `unreadable` is how many files could not be read, `alerts` why agents can't reach the app, if so.
    public static func run(_ store: Store, home: String? = nil, unreadable: Int? = nil, notices: [FormatNotice]? = nil) throws -> SelfCheck
    {
        var c = SelfCheck()
        let result = try? store.pool.read { try String.fetchOne($0, sql: "PRAGMA quick_check(1)") }
        let size = store.historyBytes.formatted(.byteCount(style: .file))
        c.app.append(
            Line(
                "History", result == "ok" ? .good : .bad,
                result == "ok"
                    ? "The database is sound and takes \(size)." : "The database is damaged. Restore a backup, or remove it to start again."
            ))
        // Nothing else in it can be relied on then, and asking may fail.
        if result != "ok" { return c }
        if let unreadable {
            c.app.append(
                Line(
                    "Agents' files", unreadable == 0 ? .good : .bad,
                    unreadable == 0
                        ? "All could be read." : unreadable == 1 ? "1 file could not be read." : "\(unreadable) files could not be read."))
        }
        let hooks = HookSetup(home: home)
        let listening = HookListener.answers()
        let on = HookSetup.clients.filter(hooks.isOn)
        c.app.append(
            Line(
                "Messages from agents", on.isEmpty ? .note : listening ? .good : .bad,
                on.isEmpty
                    ? "Off. Turn them on in Settings > Connect to be told when an agent needs you."
                    : listening ? "The app is listening." : "Agents can't reach the app. Is it running?"))
        struct Seen { var sessions: Int, last: Double, version: String }
        let seen = try store.pool.read { db in
            try Row.fetchAll(db, sql: "SELECT client, COUNT(*) n, MAX(last) last, version FROM sessions WHERE machine = '' GROUP BY client")
                .reduce(into: [String: Seen]()) {
                    $0[$1["client"]] = Seen(sessions: $1["n"], last: $1["last"], version: $1["version"])
                }
        }
        let notices = try notices ?? store.formatNotices(since: Date().addingTimeInterval(-7 * 86400))
        let found = Presence.found(home: home)
        for client in AgentClient.allCases where found.contains(client) || seen[client.rawValue] != nil {
            let s = seen[client.rawValue]
            let notice = notices.first { $0.client == client }
            var text =
                s.map {
                    "\($0.sessions == 1 ? "1 session" : "\($0.sessions.formatted()) sessions"), last on \(Date(timeIntervalSince1970: $0.last).formatted(.iso8601.year().month().day()))\($0.version.isEmpty ? "" : ", version \($0.version)")."
                }
                ?? (readsSessions(client)
                    ? "Found on this Mac, but no sessions yet."
                    : "Found on this Mac. It keeps no sessions that can be read, so only its processes are shown.")
            if HookSetup.clients.contains(client) { text += hooks.isOn(client) ? " Its hook is on." : " Its hook is off." }
            if let notice { text += " " + notice.message }
            c.agents.append(Line(client.name, notice != nil ? .bad : s == nil && readsSessions(client) ? .note : .good, text))
        }
        return c
    }
    private static func readsSessions(_ c: AgentClient) -> Bool { ![.claudeDesktop, .grokBot].contains(c) }
}
