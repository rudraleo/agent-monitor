import Darwin
import Foundation

public struct AgentProcess: Identifiable, Sendable, Hashable {
    public var id: Int32 { pid }
    public var pid: Int32
    public var ppid: Int32
    /// The agent process this one works for (itself for the agent).
    public var root: Int32
    public var name: String
    public var role: String
    public var client: AgentClient
    public var cwd: String
    public var started: Date
    /// Percent of one core.
    public var cpu: Double
    public var memory: UInt64
    public var watts: Double
    public var threads: Int
    public var session: String?
}

/// Finds agent processes and everything they started, and measures them.
/// Reads only this user's processes; no elevated rights needed.
public final class ProcessSampler: @unchecked Sendable {
    private struct Info {
        var ppid: Int32, started: Double, cpuNanos: UInt64, memory: UInt64, energy: UInt64
        var threads: Int, path: String, comm: String
    }
    private struct Meter { var started: Double, cpuNanos: UInt64, energy: UInt64, at: Double }

    private var meters: [Int32: Meter] = [:]
    private var kinds: [String: AgentClient?] = [:]
    /// Looking up a path is the slowest part of a sample. A process that becomes another program gets a new `comm`.
    private var paths: [Int32: (started: Double, comm: String, path: String)] = [:]
    private var labels: [Int32: (started: Double, name: String, role: String)] = [:]
    private let timebase: Double = {
        var t = mach_timebase_info_data_t()
        mach_timebase_info(&t)
        return Double(t.numer) / Double(max(1, t.denom))
    }()

    public init() {}

    public func sample() -> [AgentProcess] {
        var pids = [pid_t](repeating: 0, count: Int(proc_listallpids(nil, 0)) + 512)
        let n = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        guard n > 0 else { return [] }
        let now = ProcessInfo.processInfo.systemUptime

        var all: [Int32: Info] = [:]
        for pid in pids.prefix(Int(n)) where pid > 0 {
            if let i = read(pid) { all[pid] = i }
        }

        // The nearest agent ancestor owns a process, so Claude Code started by
        // Claude Desktop counts as Claude Code.
        var clients: [Int32: AgentClient] = [:]
        for (pid, i) in all {
            let key = i.path + "\0" + i.comm
            if kinds[key] == nil { kinds[key] = .some(Self.client(path: i.path, comm: i.comm)) }
            if let c = (kinds[key] ?? nil) ?? scriptClient(pid, i) { clients[pid] = c }
        }
        func owner(_ pid: Int32) -> (Int32, AgentClient)? {
            var p = pid
            var found: (Int32, AgentClient)?
            for _ in 0..<40 {
                guard let i = all[p] else { break }
                if let c = clients[p] {
                    if let f = found, f.1 != c { break }
                    found = (p, c)
                    // Two command-line agents of the same kind are separate sessions.
                    if [.claudeCode, .grokCLI, .codex, .openCode, .geminiCLI, .copilotCLI, .cline, .aider].contains(c) { break }
                }
                p = i.ppid
                if p <= 1 { break }
            }
            return found
        }

        var result: [AgentProcess] = []
        var nextMeters: [Int32: Meter] = [:]
        for (pid, i) in all {
            guard let (root, client) = owner(pid) else { continue }
            var cpu = 0.0
            var watts = 0.0
            if let m = meters[pid], m.started == i.started, now > m.at {
                let dt = now - m.at
                cpu = Double(i.cpuNanos &- min(i.cpuNanos, m.cpuNanos)) / 1e9 / dt * 100
                watts = Double(i.energy &- min(i.energy, m.energy)) / 1e9 / dt
            }
            nextMeters[pid] = Meter(started: i.started, cpuNanos: i.cpuNanos, energy: i.energy, at: now)
            if labels[pid]?.started != i.started {
                let l = Self.label(pid: pid, info: (i.path, i.comm), isRoot: root == pid)
                labels[pid] = (i.started, l.name, l.role)
            }
            result.append(
                AgentProcess(
                    pid: pid, ppid: i.ppid, root: root, name: labels[pid]!.name, role: labels[pid]!.role,
                    client: client, cwd: root == pid ? Self.cwd(pid) : "",
                    started: Date(timeIntervalSince1970: i.started), cpu: cpu, memory: i.memory,
                    watts: watts, threads: i.threads))
        }
        meters = nextMeters
        paths = paths.filter { all[$0.key] != nil }
        labels = labels.filter { nextMeters[$0.key] != nil }
        scripts = scripts.filter { all[$0.key] != nil }
        return result
    }

    /// For tests: the memory counted for each of these processes.
    func readings(_ pids: [Int32]) -> [Int32: UInt64] {
        Dictionary(uniqueKeysWithValues: pids.compactMap { p in read(p).map { (p, $0.memory) } })
    }

    private func read(_ pid: pid_t) -> Info? {
        var t = proc_taskallinfo()
        let size = Int32(MemoryLayout<proc_taskallinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTASKALLINFO, 0, &t, size) == size,
            t.pbsd.pbi_uid == getuid()
        else { return nil }
        var ru = rusage_info_v6()
        let ok = withUnsafeMutablePointer(to: &ru) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V6, $0)
            }
        }
        let comm = withUnsafeBytes(of: t.pbsd.pbi_comm) {
            String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
        }
        let started = Double(t.pbsd.pbi_start_tvsec) + Double(t.pbsd.pbi_start_tvusec) / 1e6
        let path: String
        if let p = paths[pid], p.started == started, p.comm == comm {
            path = p.path
        } else {
            var buf = [CChar](repeating: 0, count: 4096)
            path = proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 ? String(cString: buf) : ""
            paths[pid] = (started, comm, path)
        }
        // Task times are in Mach ticks, not nanoseconds, on Apple silicon.
        let ticks = Double(t.ptinfo.pti_total_user + t.ptinfo.pti_total_system)
        return Info(
            ppid: Int32(t.pbsd.pbi_ppid),
            started: started,
            cpuNanos: UInt64(ticks * timebase),
            memory: ok == 0 ? ru.ri_phys_footprint : t.ptinfo.pti_resident_size,
            energy: ok == 0 ? ru.ri_energy_nj : 0, threads: Int(t.ptinfo.pti_threadnum),
            path: path, comm: comm)
    }

    /// Some agents are scripts, so the program is Node or Python and the script says which agent it is.
    private var scripts: [Int32: (started: Double, client: AgentClient?)] = [:]
    private func scriptClient(_ pid: Int32, _ i: Info) -> AgentClient? {
        let base = (i.path as NSString).lastPathComponent
        guard ["node", "bun", "python", "Python"].contains(where: { base.hasPrefix($0) }) else { return nil }
        if let s = scripts[pid], s.started == i.started { return s.client }
        let c = Self.client(script: Self.arguments(pid).dropFirst().first { !$0.hasPrefix("-") } ?? "")
        scripts[pid] = (i.started, c)
        return c
    }
    static func client(script: String) -> AgentClient? {
        if script.contains("/@google/gemini-cli/") { return .geminiCLI }
        if script.contains("/@github/copilot/") { return .copilotCLI }
        if script.contains("/@anthropic-ai/claude-code/") { return .claudeCode }
        if script.contains("/@openai/codex/") { return .codex }
        if script.contains("/@xai-official/grok/") { return .grokCLI }
        return switch (script as NSString).lastPathComponent {
        case "gemini": .geminiCLI
        case "copilot": .copilotCLI
        case "opencode": .openCode
        case "cline": .cline
        case "aider": .aider
        default: nil
        }
    }

    static func client(path: String, comm: String) -> AgentClient? {
        let last = (path as NSString).lastPathComponent
        if last == "claude" || (comm == "claude" && !path.contains("/Claude.app/")) { return .claudeCode }
        // The terminal installer names the program after its version.
        if (path as NSString).deletingLastPathComponent.hasSuffix("/claude/versions") { return .claudeCode }
        if path.contains("/Claude.app/") { return .claudeDesktop }
        if path.contains("/Grok Bot") || path.contains("/.grokbot/") { return .grokBot }
        if path.contains("/Grok Build.app/") || path.contains("/Cursor.app/") { return .grokDesktop }
        if last == "grok" || last == "grok-native" || comm == "grok" || comm == "grok-agents" { return .grokCLI }
        if path.contains("/Antigravity.app/") || last == "agy" || last == "antigravity" { return .antigravity }
        if last == "codex" || comm == "codex" { return .codex }
        if last == "opencode" { return .openCode }
        if last == "copilot" { return .copilotCLI }
        if last == "cline" { return .cline }
        return nil
    }

    private static func cwd(_ pid: pid_t) -> String {
        var v = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &v, size) == size else { return "" }
        return withUnsafeBytes(of: v.pvi_cdir.vip_path) {
            String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
        }
    }

    /// A short name and role. Arguments can hold secrets, so only the script's
    /// file name is kept and nothing from here is stored.
    private static func label(pid: pid_t, info: (path: String, comm: String), isRoot: Bool) -> (name: String, role: String) {
        let base = info.path.isEmpty ? info.comm : (info.path as NSString).lastPathComponent
        if isRoot { return (base, "Agent") }
        if ["zsh", "bash", "sh", "fish"].contains(base) { return (base, "Shell") }
        if base.contains("Helper") || base.contains("crashpad") { return (base, "App helper") }
        let args = arguments(pid)
        let mcp = args.prefix(6).contains { $0.lowercased().contains("mcp") }
        var name = base
        let runtime = ["node", "python", "Python", "bun", "deno", "uv", "ruby"].contains { base.hasPrefix($0) }
        if runtime, let script = args.dropFirst().first(where: { !$0.hasPrefix("-") }) {
            name = "\(base) · \((script as NSString).lastPathComponent.prefix(40))"
        }
        return (name, mcp ? "MCP server" : "Command")
    }

    /// Everything the kernel keeps about how a process was started. Empty if refused.
    static func argumentBuffer(_ pid: pid_t) -> [UInt8] {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4 else { return [] }
        var buf = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buf, &size, nil, 0) == 0, size > 4 else { return [] }
        return Array(buf.prefix(size))
    }

    /// One value from the environment a process was started with.
    static func environment(_ pid: pid_t, _ name: String) -> String? {
        let start = Array("\(name)=".utf8)
        return argumentBuffer(pid).split(separator: 0).last { $0.starts(with: start) }.map {
            String(decoding: $0.dropFirst(start.count), as: UTF8.self)
        }
    }

    private static func arguments(_ pid: pid_t) -> [String] {
        let buf = argumentBuffer(pid)
        let size = buf.count
        guard size > 4 else { return [] }
        let argc = buf.withUnsafeBytes { Int($0.loadUnaligned(as: Int32.self)) }
        // Layout: argc, executable path, NUL padding, then argc strings, then the environment.
        var i = 4
        while i < size, buf[i] != 0 { i += 1 }
        while i < size, buf[i] == 0 { i += 1 }
        var out: [String] = []
        while out.count < argc, i < size {
            let end = buf[i..<size].firstIndex(of: 0) ?? size
            out.append(String(decoding: buf[i..<end], as: UTF8.self))
            i = end + 1
        }
        return out
    }
}

/// Ends an agent and what it started, when the user asks.
public enum ProcessStop {
    /// An agent and everything it started, other agents included.
    public static func group(_ root: Int32, in all: [AgentProcess]) -> [AgentProcess] {
        let byID = Dictionary(all.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
        return all.filter {
            if $0.root == root { return true }
            var p = $0.ppid
            for _ in 0..<40 {
                if p == root { return true }
                guard let up = byID[p] else { return false }
                p = up.ppid
            }
            return false
        }
    }

    /// Asks them to quit, or with `force` ends them at once. Returns how many were signalled.
    /// Process ids are used again, so each must still be the process that was shown.
    @discardableResult
    public static func stop(_ group: [AgentProcess], force: Bool = false) -> Int {
        let own = Set([getpid()] + ProcessPlace.ancestors(getpid()))
        // The agent first, so it can end its own commands and doesn't start new ones.
        let order = group.sorted { a, b in (a.pid == a.root ? 0 : 1, a.pid) < (b.pid == b.root ? 0 : 1, b.pid) }
        return order.filter { $0.pid > 1 && !own.contains($0.pid) && isSame($0) && kill($0.pid, force ? SIGKILL : SIGTERM) == 0 }.count
    }
    public static func isRunning(_ p: AgentProcess) -> Bool { isSame(p) }

    private static func isSame(_ p: AgentProcess) -> Bool {
        guard let i = ProcessPlace.info(p.pid), i.pbi_uid == getuid(), i.pbi_status != UInt32(SZOMB) else { return false }
        return abs(Double(i.pbi_start_tvsec) + Double(i.pbi_start_tvusec) / 1e6 - p.started.timeIntervalSince1970) < 0.01
    }
}
