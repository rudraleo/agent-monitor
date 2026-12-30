import Foundation
import GRDB

/// Brings the store up to date with every agent's transcript files.
public final class Indexer: @unchecked Sendable {
    public struct Progress: Sendable, Equatable {
        public var bytesLeft: Int64 = 0
        public var filesLeft = 0
        public var changed = false
        /// Files that could not be read this pass, by path.
        public var failures: [String: String] = [:]
        /// Agents whose newest records gave nothing.
        public var unread: [FormatNotice] = []
        public init() {}
    }

    private let store: Store
    private let rescan: Double
    private let own: [any TranscriptAdapter]
    private var sources: [(file: SourceFile, adapter: any TranscriptAdapter)] = []
    private var listed = -Double.infinity
    /// Whether every total has been compared since this began. The app may have been closed before the last one was.
    private var filled = false, lookedAgain = false, foundRisks = false
    private var known: [String: (offset: Int64, state: FileState)] = [:]

    public convenience init(store: Store) {
        self.init(
            store: store,
            adapters: [
                ClaudeAdapter(), GrokAdapter(), AntigravityAdapter(), CodexAdapter(), CursorAdapter(), GeminiAdapter(), CopilotAdapter(),
                ClineAdapter(), OpenCodeAdapter(),
                AiderAdapter(folders: { (try? store.projects()) ?? [] }),
            ], rescan: 10)
    }

    init(store: Store, adapters: [any TranscriptAdapter], rescan: Double = 0) {
        self.rescan = rescan
        self.store = store
        self.own = adapters
        self.adapters = adapters
    }

    private var adapters: [any TranscriptAdapter]
    /// For tests: looks for new files on the next pass.
    func lookAgain() { listed = -.infinity }
    /// Also reads what was copied from these computers. Call from the same queue as `update`.
    public func include(_ all: [Machine], in machines: Machines) {
        adapters = own + machines.adapters(all)
        listed = -.infinity
    }

    private static func size(_ path: String) -> Int64? {
        var st = stat()
        return stat(path, &st) == 0 ? Int64(st.st_size) : nil
    }

    /// One pass. Call from a single queue. Oldest files go first, so history shared
    /// with a fork is credited to the session it came from.
    @discardableResult
    public func update(
        budget: Int = .max, onProgress: ((Progress) -> Void)? = nil
    ) throws -> Progress {
        var work: [(file: SourceFile, adapter: any TranscriptAdapter, size: Int64, born: Double)] = []
        // New files are looked for every ten seconds; known ones are checked every pass.
        let now = ProcessInfo.processInfo.systemUptime
        if now - listed >= rescan {
            listed = now
            sources = adapters.flatMap { a in a.discover().map { ($0, a) } }
        }
        for (f, adapter) in sources {
            if let r = adapter.revision(f) {
                work.append((f, adapter, r, 0))
                continue
            }
            var st = stat()
            guard stat(f.path, &st) == 0 else { continue }
            // Claude Code links a subagent's file into the fork of its session. The link is newer than the file.
            var own = stat()
            if lstat(f.path, &own) == 0 { st.st_birthtimespec = own.st_birthtimespec }
            work.append((f, adapter, Int64(st.st_size), Double(st.st_birthtimespec.tv_sec) + Double(st.st_birthtimespec.tv_nsec) / 1e9))
        }
        work.sort { $0.born < $1.born }

        var progress = Progress()
        var pending: [(file: SourceFile, adapter: any TranscriptAdapter, size: Int64)] = []
        for w in work {
            let entry = try load(w.file.path)
            if w.adapter.revision(w.file) != nil {
                if entry.offset != w.size { pending.append((w.file, w.adapter, w.size)) }
                continue
            }
            if entry.offset > w.size { try reset(w.file) }
            let offset = known[w.file.path]!.offset
            if w.size > offset {
                pending.append((w.file, w.adapter, w.size))
                progress.bytesLeft += w.size - offset
            }
        }
        progress.filesLeft = pending.count
        progress.unread = unread()
        onProgress?(progress)

        var spent = 0
        var read: Set<String> = []
        for p in pending {
            var done = false
            if p.file.client == .claudeCode { read.insert(p.file.session) }
            while !done {
                let before = known[p.file.path]!.offset
                do {
                    if p.adapter.revision(p.file) != nil {
                        try replace(p.file, adapter: p.adapter, revision: p.size)
                        progress.changed = true
                        spent += 1 << 20
                        done = true
                        continue
                    }
                    done = try step(p.file, adapter: p.adapter)
                } catch {
                    progress.failures[p.file.path] = String(describing: error)
                    done = true
                }
                let bytes = known[p.file.path]!.offset - before
                if bytes > 0 { progress.changed = true }
                progress.bytesLeft = max(0, progress.bytesLeft - bytes)
                spent += Int(bytes)
                onProgress?(progress)
                if spent >= budget {
                    try fill(read)
                    return progress
                }
            }
            progress.filesLeft -= 1
        }
        try fill(read)
        if !filled {
            try store.pool.write { try Unlogged.fillAll($0) }
            filled = true
        }
        if !lookedAgain {
            if try Again.look(store) { progress.changed = true }
            lookedAgain = try store.pool.read { try Bool.fetchOne($0, sql: "SELECT EXISTS(SELECT 1 FROM again)") } == false
        }
        if !foundRisks { foundRisks = try store.findRisks() }
        progress.unread = unread()
        return progress
    }

    /// A session's subagents have files of their own, so its total is compared once all that was new has been read.
    private func fill(_ sessions: Set<String>) throws {
        if sessions.isEmpty { return }
        try store.pool.write { try Unlogged.fill(sessions, $0) }
    }

    private func unread() -> [FormatNotice] {
        FormatNotice.merged(
            sources.compactMap { f, _ in
                // Requests an agent makes for itself often leave their tokens out.
                guard let s = known[f.path]?.state, (s.unread ?? 0) >= FormatCheck.unread, f.agent != ClaudeAdapter.sideCalls else {
                    return nil
                }
                // Records that can't be understood have no time either, so the file's own is used.
                let at =
                    (try? FileManager.default.attributesOfItem(atPath: f.path)[.modificationDate] as? Date)
                    ?? Date(timeIntervalSince1970: s.last)
                return FormatNotice(client: f.client, signs: [.unread], version: s.version, at: at)
            })
    }

    private func load(_ path: String) throws -> (offset: Int64, state: FileState) {
        if let k = known[path] { return k }
        let row = try store.pool.read {
            try Row.fetchOne($0, sql: "SELECT offset, state FROM files WHERE path = ?", arguments: [path])
        }
        var entry: (Int64, FileState) = (0, FileState())
        if let row, let s = try? JSONDecoder().decode(FileState.self, from: row["state"] as Data) {
            entry = (row["offset"], s)
        }
        known[path] = entry
        return entry
    }

    /// The file got shorter, so it was rewritten: forget its rows and read it again.
    private func reset(_ f: SourceFile) throws {
        let saved = try store.pool.read { try Int64.fetchAll($0, sql: "SELECT id FROM events WHERE path = ?", arguments: [f.path]) }
        try store.archive.remove(events: saved)
        try store.pool.write { db in
            try db.execute(sql: "DELETE FROM events WHERE path = ?", arguments: [f.path])
            try db.execute(sql: "DELETE FROM usage WHERE path = ?", arguments: [f.path])
            try db.execute(sql: "DELETE FROM totals WHERE path = ?", arguments: [f.path])
            try db.execute(sql: "DELETE FROM pulls WHERE path = ?", arguments: [f.path])
            try db.execute(sql: "DELETE FROM files WHERE path = ?", arguments: [f.path])
        }
        known[f.path] = (0, FileState())
    }

    /// Keeps the long text an adapter came across, if the user wants copies.
    private func keep(_ long: Writer.LongText?) throws {
        guard let long, !long.bodies.isEmpty else { return }
        try store.keep(Array(long.bodies.values))
    }

    /// Reads all of a file that is not one record a line, in place of what was stored of it.
    private func replace(_ f: SourceFile, adapter: any TranscriptAdapter, revision: Int64) throws {
        let records = try adapter.records(f)
        func stored() throws -> [(id: Int64, call: String, ts: Double)] {
            try store.pool.read {
                try Row.fetchAll($0, sql: "SELECT id, COALESCE(call_id, '') c, ts FROM events WHERE path = ?", arguments: [f.path]).map {
                    ($0["id"], $0["c"], $0["ts"])
                }
            }
        }
        let old = try stored()
        let long = adapter.savesText ? Writer.LongText() : nil
        var state = FileState()
        try store.pool.write { db in
            try db.execute(sql: "DELETE FROM events WHERE path = ?", arguments: [f.path])
            try db.execute(sql: "DELETE FROM usage WHERE path = ?", arguments: [f.path])
            let out = try Writer(db: db, file: f, long: long)
            let before = db.totalChangesCount
            for (i, o) in records.enumerated() {
                try adapter.parse(
                    o, line: LineScanner.Line(bytes: UnsafeRawBufferPointer(start: nil, count: 0), offset: Int64(i)), state: &state,
                    out: out)
            }
            if !records.isEmpty, db.totalChangesCount == before, !out.isDeleted(state.last) { state.unread = records.count }
            adapter.finish(f, state: &state)
            try out.save(state)
            try db.execute(
                sql: "INSERT OR REPLACE INTO files VALUES (?,?,?)", arguments: [f.path, revision, try JSONEncoder().encode(state)])
        }
        if store.canKeep {
            try store.archive.remove(events: old.map(\.id))
            try keep(long)
        } else {
            // The text can't be saved again now, so what was saved before stays with its events.
            let new = Dictionary(try stored().filter { !$0.call.isEmpty }.map { ($0.call, $0) }, uniquingKeysWith: { a, _ in a })
            try store.archive.move(old.compactMap { o in new[o.call].map { (o.id, $0.id, $0.ts) } })
            try store.archive.remove(events: old.filter { new[$0.call] == nil }.map(\.id))
        }
        known[f.path] = (revision, state)
    }

    /// Reads one slice. Rows, state and offset commit together, so stopping midway
    /// never loses or repeats a line. Returns true at the end of the file.
    private func step(_ f: SourceFile, adapter: any TranscriptAdapter) throws -> Bool {
        let start = known[f.path]!.offset
        var state = known[f.path]!.state
        let long = adapter.savesText ? Writer.LongText() : nil
        let next = try store.pool.write { db -> Int64 in
            let out = try Writer(db: db, file: f, long: long)
            let next = try LineScanner.scan(path: f.path, from: start, budget: 32 << 20) { line in
                if adapter.skips(line) { return }
                // Every record is JSON, so one that isn't says more than one of an unknown kind.
                guard let o = line.json() else {
                    state.unread = (state.unread ?? 0) + 10
                    return
                }
                let before = db.totalChangesCount
                try adapter.parse(o, line: line, state: &state, out: out)
                state.unread = db.totalChangesCount == before && !out.isDeleted(state.last) ? (state.unread ?? 0) + 1 : 0
            }
            if next > start {
                adapter.finish(f, state: &state)
                try out.save(state)
                try db.execute(
                    sql: "INSERT OR REPLACE INTO files VALUES (?,?,?)",
                    arguments: [f.path, next, try JSONEncoder().encode(state)])
            }
            return next
        }
        try keep(long)
        known[f.path] = (next, state)
        return next == start || next >= (Self.size(f.path) ?? 0)
    }
}
