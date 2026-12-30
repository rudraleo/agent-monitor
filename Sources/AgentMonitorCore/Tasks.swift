import Foundation
import GRDB

/// One step of the plan an agent keeps for itself.
public struct AgentTask: Identifiable, Sendable, Hashable {
    public enum State: Sendable { case waiting, active, done }
    public var id: String
    public var title: String
    public var state: State
}

/// Rebuilds an agent's current task list from the calls that made and changed it.
public enum TaskList {
    public struct Call: Sendable {
        var tool: String, input: String, result: String
    }
    static let tools = ["TodoWrite", "TaskCreate", "TaskUpdate", "todo_write", "mcp__ccd_turn__update_plan"]

    static func build(_ calls: [Call]) -> [AgentTask] {
        var tasks: [AgentTask] = []
        for c in calls {
            guard let o = PluginContents.object(Data(c.input.utf8)) else { continue }
            switch ToolName.short(c.tool) {
            case "TodoWrite": tasks = steps(o.list("todos"))
            case "todo_write":
                let sent = steps(o.list("todos"))
                if !o.bool("merge") {
                    tasks = sent
                    continue
                }
                for (t, raw) in zip(sent, o.list("todos")) {
                    if let i = tasks.firstIndex(where: { $0.id == t.id }) {
                        if raw["status"] != nil { tasks[i].state = t.state }
                        if !t.title.isEmpty { tasks[i].title = t.title }
                    } else {
                        tasks.append(t)
                    }
                }
            case "TaskCreate":
                // The number is only in the reply: "Task #3 created successfully".
                guard let r = c.result.range(of: #"#\d+"#, options: .regularExpression) else { continue }
                // Finished work is cleared away once something new is planned.
                if !tasks.isEmpty, tasks.allSatisfy({ $0.state == .done }) { tasks = [] }
                tasks.append(AgentTask(id: String(c.result[r].dropFirst()), title: o.str("subject"), state: .waiting))
            case "TaskUpdate":
                guard let i = tasks.firstIndex(where: { $0.id == o.str("taskId") }) else { continue }
                if o.str("status") == "deleted" {
                    tasks.remove(at: i)
                    continue
                }
                if !o.str("subject").isEmpty { tasks[i].title = o.str("subject") }
                if !o.str("status").isEmpty { tasks[i].state = state(o.str("status")) }
            case "update_plan":
                if o["items"] != nil {
                    tasks = steps(o.list("items"))
                    continue
                }
                func set(_ n: Int, _ s: AgentTask.State) { if tasks.indices.contains(n - 1) { tasks[n - 1].state = s } }
                if o.bool("advance"), let i = tasks.firstIndex(where: { $0.state == .active }) { tasks[i].state = .done }
                for n in o["done"] as? [Int] ?? [] { set(n, .done) }
                if o["start"] != nil { set(o.int("start"), .active) }
                if !tasks.contains(where: { $0.state == .active }), let i = tasks.firstIndex(where: { $0.state == .waiting }) {
                    tasks[i].state = .active
                }
            default: break
            }
        }
        return tasks
    }

    private static func steps(_ list: [JSON]) -> [AgentTask] {
        list.enumerated().map { i, o in
            AgentTask(id: o.str("id").isEmpty ? "\(i + 1)" : o.str("id"), title: o.str("content"), state: state(o.str("status")))
        }
    }
    private static func state(_ s: String) -> AgentTask.State {
        switch s {
        case "completed", "cancelled": .done
        case "in_progress": .active
        default: .waiting
        }
    }
}

extension Store {
    /// The main agent's task list as it stands now.
    public func tasks(session: String) throws -> [AgentTask] {
        let rows = try pool.read {
            try Row.fetchAll(
                $0,
                sql: """
                    SELECT e.*, '' AS stitle, 'claudeCode' AS client FROM events e
                    WHERE e.session = ? AND e.agent = '' AND e.kind = 'tool' AND e.status = 'ok'
                      AND e.tool IN (\(TaskList.tools.map { _ in "?" }.joined(separator: ","))) ORDER BY e.ts, e.id
                    """, arguments: StatementArguments([session] + TaskList.tools)
            ).map(Self.event)
        }
        return TaskList.build(
            rows.map { e in
                TaskList.Call(tool: e.tool, input: Writer.isClipped(e.preview) ? detail(e).input : e.preview, result: e.result)
            })
    }
}
