import Foundation

/// Invented processes for README screenshots, in place of the ones on this Mac. See Scripts/demo-data.py.
public enum Demo {
    private struct Entry: Decodable {
        var pid: Int32, root: Int32, name: String, role: String, client: AgentClient, cwd: String, started: Double
        var cpu: Double, memory: UInt64, watts: Double, threads: Int
    }

    /// Reads the list again each time, and moves the readings a little so charts look alive.
    public static func processes(_ file: String, now: Date = Date()) -> [AgentProcess] {
        guard let d = FileManager.default.contents(atPath: file), let all = try? JSONDecoder().decode([Entry].self, from: d) else {
            return []
        }
        return all.map { e in
            let wave = 1 + 0.25 * sin(now.timeIntervalSince1970 / 7 + Double(e.pid))
            return AgentProcess(
                pid: e.pid, ppid: e.root == e.pid ? 1 : e.root, root: e.root, name: e.name, role: e.role, client: e.client, cwd: e.cwd,
                started: Date(timeIntervalSince1970: e.started), cpu: e.cpu * wave, memory: e.memory, watts: e.watts * wave,
                threads: e.threads)
        }
    }
}
