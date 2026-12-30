import Foundation

public enum AgentClient: String, Codable, CaseIterable, Sendable, Identifiable {
    case claudeCode, claudeDesktop, grokCLI, grokDesktop, grokBot, antigravity, codex
    case geminiCLI, openCode, copilotCLI, cline, aider

    public var id: String { rawValue }
    public var name: String {
        switch self {
        case .claudeCode: "Claude Code"
        case .claudeDesktop: "Claude Desktop"
        case .grokCLI: "Grok CLI"
        case .grokDesktop: "Grok Build"
        case .grokBot: "Grok Bot"
        case .antigravity: "Antigravity"
        case .codex: "Codex"
        case .geminiCLI: "Gemini CLI"
        case .openCode: "OpenCode"
        case .copilotCLI: "Copilot CLI"
        case .cline: "Cline"
        case .aider: "Aider"
        }
    }
}

public enum SessionStatus: String, Codable, Sendable, CaseIterable {
    case needsYou, working, idle
    /// Finished its turn in a Claude project, whose coordinator starts the next one.
    case standby
    case ended
    public var label: String {
        switch self {
        case .needsYou: "Needs you"
        case .working: "Working"
        case .idle: "Your turn"
        case .standby: "Standing by"
        case .ended: "Ended"
        }
    }
}

public enum EventKind: String, Codable, Sendable, CaseIterable {
    case prompt, reply, thinking, tool, hook, plan, compaction, error, system
    public var label: String { rawValue.prefix(1).uppercased() + rawValue.dropFirst() }
}

public struct SessionRow: Identifiable, Sendable, Hashable {
    public var id: String
    public var client: AgentClient
    public var nativeID: String
    public var title: String
    public var cwd: String
    public var model: String
    public var branch: String
    public var version: String
    public var entrypoint: String
    public var permissionMode: String
    public var effort: String
    public var started: Date
    public var last: Date
    /// The latest sign of life from the session or any of its subagents.
    public var lastActivity: Date
    public var contextTokens: Int
    public var contextWindow: Int
    /// Where this agent usually compacts, when that is known and below the window;
    /// otherwise the window. Zero means unknown.
    public var contextLimit = 0
    public var compactions: Int
    public var tokensIn = 0
    public var tokensCached = 0
    public var tokensOut = 0
    /// Nil when no price is known for any of the session's usage.
    public var cost: Double?
    public var toolCalls = 0
    public var toolErrors = 0
    public var subagents = 0
    /// Tool calls copied from the session this one was forked from.
    public var copiedCalls = 0
    public var billing = Billing.unknown
    /// The other computer this came from, or empty for this Mac.
    public var machine = ""
    /// Started from a Claude project, where a coordinator passes messages on.
    public var inProject = false
    /// The session this one was copied from, by a fork or a move to the background.
    public var parent: String?
    /// What the person added to it.
    public var mark = SessionMark()
    /// Runs on its own, without a window.
    public var inBackground = false
    /// The background session this conversation was moved to, and goes on in.
    public var movedTo: String?
    // Live overlay, filled from running processes.
    public var status: SessionStatus = .ended
    public var statusIsEstimated = false
    public var pid: Int32?
    public var cpu: Double = 0
    public var memory: UInt64 = 0
    public var watts: Double = 0

    public var project: String {
        cwd.isEmpty ? "Unknown project" : (cwd as NSString).lastPathComponent
    }
    public var contextFraction: Double {
        contextLimit > 0 ? min(1, Double(contextTokens) / Double(contextLimit)) : 0
    }
    public var totalTokens: Int { tokensIn + tokensCached + tokensOut }
}

public struct EventRow: Identifiable, Sendable, Hashable {
    public var id: Int64
    public var session: String
    public var agent: String
    public var ts: Date
    public var kind: EventKind
    public var tool: String
    public var title: String
    public var preview: String
    public var result: String
    /// "running", "ok" or "error" for tools and hooks; empty otherwise.
    public var status: String
    /// The matching part of the full text, when a search found it only there.
    public var excerpt: String?
    public var decision: String
    public var durationMS: Int?
    public var path: String
    public var offset: Int64
    public var length: Int64
    public var resultOffset: Int64
    public var resultLength: Int64
    // Joined for feeds.
    public var sessionTitle = ""
    public var client: AgentClient = .claudeCode
}

public struct SubagentRow: Identifiable, Sendable, Hashable {
    public var id: String
    public var type: String
    public var description: String
    public var model: String
    public var started: Date
    public var last: Date
    public var tokens: Int
    public var cost: Double?
    public var toolCalls: Int
}

public struct ToolStat: Identifiable, Sendable, Hashable {
    public var id: String { name }
    public var name: String
    public var calls: Int
    public var errors: Int
    public var averageMS: Double
    public var maxMS: Double
    public var totalMS: Double
    public var last: Date

    /// "mcp__server__tool" splits into its server; everything else is built in.
    public var server: String { ToolName.server(name) ?? "Built in" }
    public var shortName: String { ToolName.short(name) }
}

public enum ToolName {
    public static func server(_ name: String) -> String? {
        guard name.hasPrefix("mcp__") else { return nil }
        let rest = name.dropFirst(5)
        guard let r = rest.range(of: "__") else { return String(rest) }
        return String(rest[..<r.lowerBound])
    }
    public static func short(_ name: String) -> String {
        guard name.hasPrefix("mcp__"), let r = name.dropFirst(5).range(of: "__") else { return name }
        return String(name[r.upperBound...])
    }
}

/// One slice of what fills an agent's context window.
public struct ContextSlice: Identifiable, Sendable, Hashable, Codable {
    public var id: String { name }
    public var name: String
    public var tokens: Int
    public var detail: String
}

public struct ContextBreakdown: Sendable {
    public var total: Int
    public var window: Int
    public var slices: [ContextSlice]
    /// Definition size per tool, largest first.
    public var tools: [ContextSlice]
    public var compactions: Int
    public var lastCompactionAt: Int
}

public struct UsagePoint: Identifiable, Sendable, Hashable {
    public var id: String { "\(ts.timeIntervalSince1970)-\(series)" }
    public var ts: Date
    public var series: String
    public var value: Double
}

public struct UsageGroup: Identifiable, Sendable, Hashable {
    public var id: String { name }
    /// Different for each group: folders that share a last name are written in full.
    public var name: String
    public var requests: Int
    public var input: Int
    public var cacheWrite: Int
    public var cacheRead: Int
    public var output: Int
    public var cost: Double?
    public var tokens: Int { input + cacheWrite + cacheRead + output }
}

public struct ResourceSample: Identifiable, Sendable, Hashable {
    public var id: Date { ts }
    public var ts: Date
    public var cpu: Double
    public var memory: Double
    public var watts: Double

    public init(ts: Date, cpu: Double, memory: Double, watts: Double) {
        self.ts = ts
        self.cpu = cpu
        self.memory = memory
        self.watts = watts
    }
}
