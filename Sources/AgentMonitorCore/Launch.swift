import Foundation

/// Starts or resumes an agent in the user's terminal, where it asks for permission as usual.
public struct AgentLaunch: Sendable {
    public static let clients: [AgentClient] = [.claudeCode, .grokCLI, .antigravity, .codex]

    public var client: AgentClient
    public var folder: String
    public var prompt = ""
    /// The agent's own id of a session to carry on with.
    public var resume: String?
    /// Empty leaves each of these as the agent is set up.
    public var model = "", effort = "", mode = ""

    /// What can be chosen, as value and label. Modes that skip every check are left out on purpose.
    public static func efforts(_ c: AgentClient) -> [String] {
        switch c {
        case .claudeCode: ["low", "medium", "high", "xhigh", "max"]
        case .antigravity: ["none", "low", "medium", "high", "xhigh", "max"]
        case .codex: ["minimal", "low", "medium", "high", "xhigh"]
        default: ["low", "medium", "high"]
        }
    }
    public static func modes(_ c: AgentClient) -> [(value: String, label: String)] {
        switch c {
        case .claudeCode: [("manual", "Ask before changes"), ("acceptEdits", "Accept edits"), ("plan", "Plan only"), ("auto", "Auto")]
        case .grokCLI: [("default", "Ask before changes"), ("acceptEdits", "Accept edits"), ("plan", "Plan only"), ("auto", "Auto")]
        case .antigravity: [("accept-edits", "Accept edits"), ("plan", "Plan only"), ("auto", "Auto")]
        case .codex: [("untrusted", "Ask before most commands"), ("on-request", "Ask when it needs to")]
        default: []
        }
    }
    public static func isInstalled(_ c: AgentClient, tools: AgentTools = AgentTools()) -> Bool { tool(c).flatMap(tools.path) != nil }

    var options: [String] {
        var a: [String] = []
        if !model.isEmpty { a += ["--model", model] }
        if !effort.isEmpty { a += client == .codex ? ["-c", "model_reasoning_effort=" + effort] : ["--effort", effort] }
        if !mode.isEmpty { a += [client == .antigravity ? "--mode" : client == .codex ? "--ask-for-approval" : "--permission-mode", mode] }
        return a
    }

    /// Checked before starting, in a terminal or in the app.
    func check() throws {
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder, isDirectory: &isFolder), isFolder.boolValue else {
            throw ToolError(folder.isEmpty ? "Choose a folder to work in." : "The folder \(folder) is no longer there.")
        }
        if let resume, resume.isEmpty || resume.hasPrefix("-") { throw ToolError("This session has no usable id.") }
        guard model.isEmpty || (!model.hasPrefix("-") && model.isWhole(#"[A-Za-z0-9._:/\[\]-]{1,100}"#)) else {
            throw ToolError("That isn't a model name.")
        }
        guard effort.isEmpty || Self.efforts(client).contains(effort),
            mode.isEmpty || Self.modes(client).contains(where: { $0.value == mode })
        else {
            throw ToolError("\(client.name) doesn't have that option.")
        }
        guard !(folder + prompt).contains("\0") else { throw ToolError("The text holds a character the terminal can't take.") }
    }

    public init(client: AgentClient, folder: String, prompt: String = "", resume: String? = nil) {
        (self.client, self.folder, self.prompt, self.resume) = (client, folder, prompt, resume)
    }

    static func tool(_ c: AgentClient) -> AgentTools.Tool? {
        switch c {
        case .claudeCode: .claude
        case .grokCLI: .grok
        case .antigravity: .agy
        case .codex: .codex
        default: nil
        }
    }

    var arguments: [String] {
        let text = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        var a: [String] = client == .codex && resume != nil ? ["resume"] + options : options
        if let resume { a += client == .antigravity ? ["--conversation", resume] : client == .codex ? [resume] : ["--resume", resume] }
        // After `--` a prompt that starts with a dash is not taken for an option.
        if !text.isEmpty { a += client == .antigravity ? ["--prompt-interactive=" + text] : ["--", text] }
        return a
    }

    /// Everything typed or read from history is quoted, so the shell never interprets it.
    static func quote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: #"'\''"#) + "'" }

    /// Writes a small script for the terminal to open. It deletes itself when it runs.
    public func script(tools: AgentTools, in dir: URL) throws -> URL {
        guard let tool = Self.tool(client) else { throw ToolError("\(client.name) can't be started from here.") }
        guard let path = tools.path(tool) else { throw ToolError("The \(tool.rawValue) command is not installed.") }
        try check()
        let text = """
            #!/bin/zsh -l
            rm -f -- "$0"
            cd -- \(Self.quote(folder)) || exit 1
            exec \(([path] + arguments).map(Self.quote).joined(separator: " "))

            """
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let url = dir.appendingPathComponent("\(client.name) \(UUID().uuidString.prefix(4)).command")
        guard FileManager.default.createFile(atPath: url.path, contents: Data(text.utf8), attributes: [.posixPermissions: 0o700]) else {
            throw ToolError("The start script could not be written.")
        }
        return url
    }
}
