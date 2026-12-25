import Foundation

/// Starts or resumes an agent in the user's terminal, where it asks for permission as usual.
public struct AgentLaunch: Sendable {
    public static let clients: [AgentClient] = [.claudeCode, .grokCLI, .antigravity]

    public var client: AgentClient
    public var folder: String
    public var prompt = ""
    /// The agent's own id of a session to carry on with.
    public var resume: String?

    public init(client: AgentClient, folder: String, prompt: String = "", resume: String? = nil) {
        (self.client, self.folder, self.prompt, self.resume) = (client, folder, prompt, resume)
    }

    static func tool(_ c: AgentClient) -> AgentTools.Tool? {
        switch c {
        case .claudeCode: .claude
        case .grokCLI: .grok
        case .antigravity: .agy
        default: nil
        }
    }

    var arguments: [String] {
        let text = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        var a: [String] = []
        if let resume { a += client == .antigravity ? ["--conversation", resume] : ["--resume", resume] }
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
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder, isDirectory: &isFolder), isFolder.boolValue else {
            throw ToolError(folder.isEmpty ? "Choose a folder to work in." : "The folder \(folder) is no longer there.")
        }
        if let resume, resume.isEmpty || resume.hasPrefix("-") { throw ToolError("This session has no usable id.") }
        guard !(folder + prompt).contains("\0") else { throw ToolError("The text holds a character the terminal can't take.") }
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
