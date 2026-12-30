import Foundation

extension AgentExtension {
    /// The text file behind this item, for the ones a person writes.
    public var textFile: String? {
        guard actions.contains(.edit) else { return nil }
        return kind == .skill ? path + "/SKILL.md" : path
    }
}

/// A text file as it was opened, so a change made elsewhere in the meantime is noticed.
public struct OpenText: Sendable {
    public let path: String
    public let text: String
    let original: Data?
    public var exists: Bool { original != nil }
}

extension AgentTools {
    public func open(_ path: String) throws -> OpenText {
        guard FileManager.default.fileExists(atPath: path) else { return OpenText(path: path, text: "", original: nil) }
        guard let d = FileManager.default.contents(atPath: path) else { throw ToolError("This file can't be read.") }
        guard d.count <= 1 << 20, let text = String(data: d, encoding: .utf8) else {
            throw ToolError("This file is too large or isn't plain text.")
        }
        return OpenText(path: path, text: text, original: d)
    }

    /// Keeps a backup of what was there, and refuses if the file has changed since it was opened.
    public func save(_ text: String, to file: OpenText) throws {
        // Writes through a link, so the link itself stays.
        let url = URL(fileURLWithPath: file.path).resolvingSymlinksInPath()
        if url.pathExtension == "json", PluginContents.object(Data(text.utf8)) == nil {
            throw ToolError("This isn't valid JSON, so nothing was saved.")
        }
        guard FileManager.default.contents(atPath: url.path) == file.original else {
            throw ToolError(
                "\(url.lastPathComponent) was changed by something else after you opened it. Copy your text, then open it again.")
        }
        var mode: Any = 0o644
        if let old = file.original {
            try JSONFile.backUp(old, name: url.lastPathComponent)
            mode = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.posixPermissions] ?? mode
        } else {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        try Data(text.utf8).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
    }
}

/// Claude Code settings that can be changed here: only ones with a fixed set of values, taken from
/// its published schema on 25 Dec 2026, because one wrong value makes it ignore the whole file.
/// Permission settings are left out on purpose.
public struct ClaudePreference: Identifiable, Sendable {
    public enum Value: Hashable, Sendable {
        case on(Bool)
        case text(String)
        case number(Int)
        var json: Any {
            switch self {
            case .on(let v): v
            case .text(let v): v
            case .number(let v): v
            }
        }
        public var label: String {
            switch self {
            case .on(let v): v ? "On" : "Off"
            case .number(let v): v.formatted()
            case .text(let v):
                v.replacingOccurrences(of: "_", with: " ").prefix(1).uppercased() + v.replacingOccurrences(of: "_", with: " ").dropFirst()
            }
        }
        init?(_ any: Any?) {
            switch any {
            case let n as NSNumber where CFGetTypeID(n) == CFBooleanGetTypeID(): self = .on(n.boolValue)
            case let n as NSNumber: self = .number(n.intValue)
            case let s as String: self = .text(s)
            default: return nil
            }
        }
    }
    public let id: String, title: String, detail: String, choices: [Value]
    /// What Claude Code does when the setting is missing.
    public let normal: String
    public var value: Value?

    private init(_ id: String, _ title: String, _ detail: String, _ choices: [Value], normal: String) {
        (self.id, self.title, self.detail, self.choices, self.normal) = (id, title, detail, choices, normal)
    }
    private init(_ id: String, _ title: String, _ detail: String, normal: Bool) {
        self.init(id, title, detail, [.on(true), .on(false)], normal: normal ? "On" : "Off")
    }
    private init(_ id: String, _ title: String, _ detail: String, words: [String], normal: String) {
        self.init(id, title, detail, words.map(Value.text), normal: normal)
    }

    static let all = [
        Self(
            "cleanupPeriodDays", "Keep sessions for", "Days before Claude Code deletes its own session files.",
            [7, 14, 30, 60, 90, 180, 365].map(Value.number), normal: "30"),
        Self(
            "effortLevel", "Effort", "How much the model thinks before it answers.", words: ["low", "medium", "high", "xhigh"],
            normal: "Set by the model"),
        Self("autoMemoryEnabled", "Automatic memory", "Lets Claude save what it learns about a project.", normal: true),
        Self("autoCompactEnabled", "Compact automatically", "Shortens the conversation when the context is nearly full.", normal: true),
        Self("fileCheckpointingEnabled", "File checkpoints", "Copies edited files so /rewind can restore them.", normal: true),
        Self(
            "autoUpdatesChannel", "Updates", "Stable is about a week older and skips versions with major problems.",
            words: ["stable", "latest"], normal: "Latest"),
        Self(
            "theme", "Theme", "Colours in the terminal.",
            words: ["auto", "dark", "light", "dark-daltonized", "light-daltonized", "dark-ansi", "light-ansi"], normal: "Dark"),
        Self("editorMode", "Typing mode", "Keys used in the prompt.", words: ["normal", "vim"], normal: "Normal"),
        Self(
            "preferredNotifChannel", "Terminal notifications", "How the terminal says a task is done.",
            words: ["auto", "terminal_bell", "iterm2", "iterm2_with_bell", "kitty", "ghostty", "notifications_disabled"], normal: "Auto"),
        Self("agentPushNotifEnabled", "Notifications on your phone", "Sent when Remote Control is connected.", normal: false),
        Self("awaySummaryEnabled", "Recap when you return", "One line about what happened while you were away.", normal: true),
        Self("prefersReducedMotion", "Reduce motion", "Fewer animations.", normal: false),
    ]
}

extension AgentTools {
    private var claudeSettings: String { home + "/.claude/settings.json" }

    public func claudePreferences() -> [ClaudePreference] {
        let o = PluginContents.object(FileManager.default.contents(atPath: claudeSettings)) ?? [:]
        return ClaudePreference.all.map { p in
            var p = p
            p.value = ClaudePreference.Value(o[p.id])
            return p
        }
    }

    /// A nil value takes the setting out, so Claude Code goes back to its default.
    public func set(_ p: ClaudePreference, to v: ClaudePreference.Value?) throws {
        guard v.map(p.choices.contains) ?? true else { throw ToolError("Claude Code doesn't accept that value.") }
        try JSONFile.set(claudeSettings, [p.id], v?.json)
    }
}
