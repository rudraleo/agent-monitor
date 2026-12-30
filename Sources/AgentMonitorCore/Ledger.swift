import Foundation

/// Running tally of what an agent has put in its context window, by character count.
/// Only the total is measured by the provider; the split is estimated from these sizes.
public struct ContextLedger: Codable, Sendable {
    var systemChars = 0
    var tools: [String: Int] = [:]
    var messages: [String: Int] = [:]
    /// What compaction left behind, in tokens; its make-up is not recorded.
    var carried = 0
    var lastCompactionAt = 0

    mutating func add(_ name: String, _ chars: Int) {
        if chars > 0 { messages[name, default: 0] += chars }
    }

    mutating func compacted(before: Int, after: Int) {
        messages = [:]
        carried = after
        lastCompactionAt = before
    }

    func breakdown(total: Int, window: Int, compactions: Int) -> ContextBreakdown {
        // About four characters per token, then fitted so the slices sum to the real total.
        func est(_ chars: Int) -> Double { Double(chars) / 4 }
        var raw: [(String, Double, String)] = []
        if systemChars > 0 { raw.append(("System prompt", est(systemChars), "Instructions sent with every request")) }
        let builtIn = tools.filter { ToolName.server($0.key) == nil }
        let mcp = tools.filter { ToolName.server($0.key) != nil }
        if !builtIn.isEmpty {
            raw.append(("Built-in tools", est(builtIn.values.reduce(0, +)), "\(builtIn.count) tool definitions"))
        }
        if !mcp.isEmpty {
            raw.append(("MCP tools", est(mcp.values.reduce(0, +)), "\(mcp.count) tool definitions"))
        }
        if carried > 0 {
            let fixed = raw.reduce(0) { $0 + $1.1 }
            raw.append(("Compaction summary", max(0, Double(carried) - fixed), "Kept from before the last compaction"))
        }
        for (k, v) in messages { raw.append((k, est(v), "")) }
        let sum = raw.reduce(0) { $0 + $1.1 }
        let scale = sum > 0 && total > 0 ? Double(total) / sum : 1
        return ContextBreakdown(
            total: total, window: window,
            slices: raw.map { ContextSlice(name: $0.0, tokens: Int($0.1 * scale), detail: $0.2) }
                .filter { $0.tokens > 0 }.sorted { $0.tokens > $1.tokens },
            tools: tools.map { ContextSlice(name: $0.key, tokens: Int(est($0.value)), detail: "") }
                .sorted { $0.tokens > $1.tokens },
            compactions: compactions, lastCompactionAt: lastCompactionAt)
    }
}

/// Everything remembered about one transcript file between reads.
struct FileState: Codable {
    var title = ""
    var titleIsGenerated = false
    /// The person named it. Optional, so states saved before it existed still load.
    var titleIsChosen: Bool?
    var cwd = ""
    var model = ""
    var branch = ""
    var version = ""
    var entrypoint = ""
    var permissionMode = ""
    var effort = ""
    var started = 0.0
    var last = 0.0
    var contextTokens = 0
    var contextWindow = 0
    var compactions = 0
    var ledger = ContextLedger()
    /// Antigravity results carry no call id, so they are matched in order.
    var pending: [String] = []
    /// Running totals already counted, by model. Optional, so states saved before it existed still load.
    var counts: [String: [Int]]?
    /// The model last asked, for each kind of request an agent makes for itself.
    var sent: [String: String]?
    /// Records in a row that gave nothing to store. Long runs mean the format has changed.
    var unread: Int?

    mutating func touch(_ ts: Double) {
        if started == 0 || ts < started { started = ts }
        if ts > last { last = ts }
    }
}
