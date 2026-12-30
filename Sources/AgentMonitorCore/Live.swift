import Foundation

/// Joins stored sessions to running processes and works out who is busy.
public enum Live {
    struct Registered {
        var pid: Int32, sessionID: String, status: String, started: Double
        /// The background job this is, and the one its conversation was moved to.
        var job = "", movedTo = ""
    }

    /// Claude Code's own list of live sessions. Only the .json files are opened;
    /// the .key files beside them are credentials and are never read.
    static func registry(_ dir: String = home + "/.claude/sessions") -> [Registered] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []
        return names.filter { $0.hasSuffix(".json") }.compactMap { name in
            guard let d = FileManager.default.contents(atPath: dir + "/" + name),
                let o = (try? JSONSerialization.jsonObject(with: d)) as? JSON, o.int("pid") > 0
            else { return nil }
            return Registered(
                pid: Int32(o.int("pid")), sessionID: o.str("sessionId"), status: o.str("status"),
                started: Double(o.int("startedAt")) / 1000,
                job: o.str("jobId"), movedTo: o.str("parkedJobId"))
        }
    }

    public static func join(
        sessions: [SessionRow], processes: [AgentProcess], waiting: Set<String> = [], turns: [String: TurnReport] = [:], now: Date = Date()
    ) -> (sessions: [SessionRow], processes: [AgentProcess]) {
        var joined = join(
            sessions: sessions, processes: processes, registry: registry(),
            hasRegistry: FileManager.default.fileExists(atPath: home + "/.claude/sessions"), turns: turns, now: now)
        for i in joined.sessions.indices where waiting.contains(joined.sessions[i].id) && joined.sessions[i].status != .ended {
            joined.sessions[i].status = .needsYou
        }
        return joined
    }

    static func join(
        sessions: [SessionRow], processes: [AgentProcess], registry: [Registered], hasRegistry: Bool = false,
        turns: [String: TurnReport] = [:], now: Date
    ) -> (sessions: [SessionRow], processes: [AgentProcess]) {
        var sessions = sessions
        var owner: [Int32: String] = [:]
        let roots = processes.filter { $0.root == $0.pid }
        let rootsByPID = Dictionary(roots.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
        let index = Dictionary(sessions.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { a, _ in a })

        for r in registry {
            // A dead process's id can be reused, so the process must predate the entry.
            guard let p = rootsByPID[r.pid], p.started.timeIntervalSince1970 <= r.started + 5,
                let i = index["claudeCode:\(r.sessionID)"]
            else { continue }
            owner[r.pid] = sessions[i].id
            sessions[i].pid = r.pid
            sessions[i].status = r.status == "idle" ? .idle : .working
        }

        // Other agents publish no live status. Take the newest session in the same
        // folder, and call it working if its transcript moved in the last 20 seconds.
        // The newest first, so the same process is taken each time.
        for p in roots.sorted(by: { ($0.started, $0.pid) > ($1.started, $1.pid) }) where owner[p.pid] == nil {
            // Claude Code lists its sessions, so a process of it that isn't listed is something else, such as its background service.
            if p.client == .claudeCode, hasRegistry { continue }
            guard
                let i = sessions.indices.first(where: {
                    sessions[$0].client == p.client && sessions[$0].machine.isEmpty && sessions[$0].pid == nil && !sessions[$0].cwd.isEmpty
                        && sessions[$0].cwd == p.cwd && sessions[$0].last >= p.started
                })
            else { continue }
            owner[p.pid] = sessions[i].id
            sessions[i].pid = p.pid
            sessions[i].status = now.timeIntervalSince(sessions[i].last) < 20 ? .working : .idle
            sessions[i].statusIsEstimated = true
        }
        // One desktop app serves many chats, so its processes cannot be tied to a chat.
        for i in sessions.indices where sessions[i].pid == nil && now.timeIntervalSince(sessions[i].last) < 20 {
            sessions[i].status = .working
            sessions[i].statusIsEstimated = true
        }

        for i in sessions.indices where sessions[i].pid != nil && sessions[i].statusIsEstimated {
            guard let t = turns[sessions[i].id] else { continue }
            // A report can be missed, so what the transcript shows since then counts for more.
            let last = sessions[i].last
            if t.isWorking ? now.timeIntervalSince(max(last, t.at)) > 1800 : last > t.at.addingTimeInterval(20) { continue }
            sessions[i].status = t.isWorking ? .working : .idle
            sessions[i].statusIsEstimated = false
        }

        for r in registry {
            guard let id = owner[r.pid], let i = index[id] else { continue }
            sessions[i].inBackground = !r.job.isEmpty
            // Only while the other one is open: after that, this is where to go on.
            guard !r.movedTo.isEmpty, let to = registry.first(where: { $0.job == r.movedTo }).flatMap({ owner[$0.pid] }), to != id else {
                continue
            }
            sessions[i].movedTo = to
            // Known here even when no tool call was copied.
            if let c = index[to], sessions[c].parent == nil { sessions[c].parent = id }
            if sessions[i].status == .idle { sessions[i].status = .standby }
        }
        for i in sessions.indices where sessions[i].status == .idle && sessions[i].inProject { sessions[i].status = .standby }

        let tagged = processes.map { p in
            var p = p
            p.session = owner[p.root]
            return p
        }
        for p in tagged {
            guard let s = p.session, let i = index[s] else { continue }
            sessions[i].cpu += p.cpu
            sessions[i].memory += p.memory
            sessions[i].watts += p.watts
        }
        return (sessions, tagged)
    }
}
