import CryptoKit
import Foundation

/// A git repository that lists plugins.
public struct Marketplace: Identifiable, Sendable, Hashable, Codable {
    /// The clone address, the same however the user typed it.
    public var url: String
    public var name: String
    public var clients: Set<AgentClient> = []
    /// The name each agent gave it.
    public var names: [AgentClient: String] = [:]
    public var id: String { url.lowercased() }

    /// Anthropic's directory comes with Claude Code and has no repository.
    public static let directory = "anthropic-plugin-directory"
    public var isDirectory: Bool { url == Self.directory }

    public init(url: String, name: String) {
        self.url = url
        self.name = name
    }

    /// Accepts `owner/repo`, an https address or an SSH address.
    public static func address(_ typed: String) throws -> String {
        var s = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasSuffix("/") { s.removeLast() }
        let part = "[A-Za-z0-9_.][A-Za-z0-9_.-]*"
        if s.wholeMatch(of: try Regex("\(part)/\(part)")) != nil { s = "https://github.com/" + s }
        if s.wholeMatch(of: try Regex("git@[A-Za-z0-9.-]+:[A-Za-z0-9_./~-]+")) != nil { return s.hasSuffix(".git") ? s : s + ".git" }
        guard let c = URLComponents(string: s), c.scheme == "https", let host = c.host, !host.isEmpty, c.user == nil, c.query == nil,
            c.fragment == nil,
            c.path.split(separator: "/").count >= 2
        else { throw ToolError("Enter a repository, such as owner/repo or https://github.com/owner/repo.") }
        if host == "github.com", c.path.split(separator: "/").count > 2 {
            throw ToolError("Use the repository's own address, without a branch or folder.")
        }
        return s.hasSuffix(".git") ? s : s + ".git"
    }

    public var shortAddress: String {
        isDirectory
            ? "Comes with Claude Code" : url.replacingOccurrences(of: "https://", with: "").replacingOccurrences(of: ".git", with: "")
    }
}

/// One plugin in a marketplace, and where its files are.
public struct CatalogPlugin: Identifiable, Sendable, Hashable {
    public var name: String
    public var detail = ""
    public var category = ""
    public var version = ""
    public var homepage = ""
    public var installs = 0
    /// Empty when its files can't be fetched, as for one that is made by running a command.
    public var repo = ""
    public var folder = ""
    public var ref = "HEAD"
    public var id: String { name }

    init?(_ o: JSON, marketplace url: String) {
        name = o.str("name")
        guard (try? AgentTools.checkName(name)) != nil else { return nil }
        detail = o.str("description")
        category = o.str("category")
        version = o.str("version")
        homepage = o.str("homepage")
        installs = o.int("installCount")
        let s = o.obj("source")
        let path = o["source"] as? String ?? (s.str("source") == "local" || s.str("type") == "local" ? s.str("path") : nil)
        if let path {
            repo = url
            folder = path
        } else {
            let from = s.str("source") == "github" ? s.str("repo") : s.str("url")
            repo = (try? Marketplace.address(from)) ?? ""
            folder = s.str("path")
            ref = [s.str("sha"), s.str("ref"), "HEAD"].first { !$0.isEmpty }!
        }
        folder = folder.split(separator: "/").filter { $0 != "." }.joined(separator: "/")
        // A path that climbs out of the repository, or a ref git could read as an option.
        if folder.split(separator: "/").contains("..") || folder.hasPrefix("-") || ref.hasPrefix("-") { repo = "" }
    }
}

public struct Catalog: Sendable {
    public var name: String
    public var detail = ""
    public var plugins: [CatalogPlugin]
    public var fetched: Date
}

/// Reads repositories without checking anything out, so looking at a plugin never puts its files in place.
public struct Marketplaces: Sendable {
    public let home: String
    let tools: AgentTools
    let cache: URL

    public init(home: String? = nil, cache: URL? = nil) {
        self.home = home ?? AgentMonitorCore.home
        tools = AgentTools(home: self.home)
        self.cache =
            cache
            ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("AgentMonitor/repositories")
    }

    // MARK: Where they are set up

    public func configured() -> [Marketplace] {
        var all: [String: Marketplace] = [:]
        func add(_ url: String, _ name: String, _ c: AgentClient) {
            guard let u = try? Marketplace.address(url) else { return }
            var m = all[u.lowercased()] ?? Marketplace(url: u, name: name)
            m.clients.insert(c)
            m.names[c] = name
            all[u.lowercased()] = m
        }
        for m in tools.json(.claude, ["plugin", "marketplace", "list", "--json"]) as? [JSON] ?? [] {
            add(m.str("repo").isEmpty ? m.str("url") : m.str("repo"), m.str("name"), .claudeCode)
        }
        for m in tools.json(.grok, ["plugin", "marketplace", "list", "--json"]) as? [JSON] ?? [] {
            add(m.str("gitUrl"), m.str("name"), .grokCLI)
        }
        return all.values.sorted { $0.name.lowercased() < $1.name.lowercased() }
    }

    public func add(_ m: Marketplace, to c: AgentClient) throws {
        let u = try Marketplace.address(m.url)
        switch c {
        case .claudeCode: try tools.run(.claude, ["plugin", "marketplace", "add", u, "--json"])
        case .grokCLI: try tools.run(.grok, ["plugin", "marketplace", "add", u])
        default: throw ToolError("\(c.name) has no list of marketplaces to add to.")
        }
    }

    /// Both agents also uninstall the plugins that came from it.
    public func remove(_ m: Marketplace, from c: AgentClient) throws {
        guard let name = m.names[c] else { return }
        try AgentTools.checkName(name)
        switch c {
        case .claudeCode: try tools.run(.claude, ["plugin", "marketplace", "remove", name, "--json"])
        case .grokCLI: try tools.run(.grok, ["plugin", "marketplace", "remove", name])
        default: break
        }
    }

    // MARK: Looking inside

    public func catalog(_ m: Marketplace, refresh: Bool = false) throws -> Catalog {
        if m.isDirectory {
            let all = (tools.json(.claude, ["plugin", "list", "--available", "--json"]) as? JSON ?? [:]).list("available")
            let own = all.filter { $0.str("marketplaceName") == Marketplace.directory }.compactMap { CatalogPlugin($0, marketplace: "") }
            guard !own.isEmpty else { throw ToolError("Claude Code didn't return its plugin directory.") }
            return Catalog(name: "Anthropic plugin directory", plugins: own.sorted { $0.installs > $1.installs }, fetched: .now)
        }
        let dir = try fetch(m.url, "HEAD", refresh: refresh)
        for f in [".claude-plugin", ".grok-plugin", ".cursor-plugin"] {
            guard let d = read(dir, f + "/marketplace.json") else { continue }
            guard let o = PluginContents.object(d) else { throw ToolError("This marketplace's list of plugins is not valid JSON.") }
            var seen: Set<String> = []
            let plugins = o.list("plugins").compactMap { CatalogPlugin($0, marketplace: m.url) }.filter { seen.insert($0.name).inserted }
            let detail = o.str("description").isEmpty ? o.obj("metadata").str("description") : o.str("description")
            let at = (try? FileManager.default.attributesOfItem(atPath: dir + "/FETCH_HEAD"))?[.modificationDate] as? Date
            return Catalog(name: o.str("name"), detail: detail, plugins: plugins, fetched: at ?? .now)
        }
        throw ToolError("This repository has no plugin marketplace in it.")
    }

    public func contents(_ p: CatalogPlugin) throws -> PluginContents {
        guard !p.repo.isEmpty else { throw ToolError("This plugin is made by a command, so its contents can't be shown first.") }
        let dir = try fetch(p.repo, p.ref)
        let prefix = p.folder.isEmpty ? "" : p.folder + "/"
        let all = try git(dir, ["ls-tree", "-r", "-z", "--name-only", "FETCH_HEAD"] + (prefix.isEmpty ? [] : ["--", prefix]))
        let files = String(decoding: all, as: UTF8.self).split(separator: "\0").map { String($0.dropFirst(prefix.count)) }
        guard !files.isEmpty else { throw ToolError("The plugin's folder is missing from its repository.") }
        return PluginContents(files: files) { read(dir, prefix + $0) }
    }

    private func read(_ dir: String, _ path: String) -> Data? { try? git(dir, ["cat-file", "blob", "FETCH_HEAD:" + path]) }

    /// One bare repository for each address and version, holding only the file list until a file is read.
    private func fetch(_ url: String, _ ref: String, refresh: Bool = false) throws -> String {
        let u = try Marketplace.address(url)
        let key = SHA256.hash(data: Data("\(u)\n\(ref)".utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
        let dir = cache.appendingPathComponent(key).path
        let done = FileManager.default.fileExists(atPath: dir + "/complete")
        if done, !refresh { return dir }
        if !done {
            try? FileManager.default.removeItem(atPath: dir)
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            _ = try git(dir, ["init", "-q", "--bare"])
            _ = try git(dir, ["remote", "add", "origin", u])
        }
        _ = try git(dir, ["fetch", "-q", "--depth", "1", "--no-tags", "--filter=blob:none", "origin", ref])
        FileManager.default.createFile(atPath: dir + "/complete", contents: nil)
        return dir
    }

    private func git(_ dir: String, _ args: [String]) throws -> Data {
        let safe = ["--git-dir=" + dir, "-c", "core.hooksPath=/dev/null", "-c", "credential.interactive=false"]
        let r = try Program.run(
            "/usr/bin/git", safe + args, home: home,
            extra: [
                // Never stop to ask, and never run a helper named in an address.
                "GIT_TERMINAL_PROMPT": "0", "GIT_ALLOW_PROTOCOL": "https:ssh", "GIT_LFS_SKIP_SMUDGE": "1",
                "GIT_SSH_COMMAND": "ssh -oBatchMode=yes",
            ], timeout: 90)
        guard r.status == 0 else {
            let said = String(decoding: r.err, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if said.contains("could not read Username") || said.contains("not found") {
                throw ToolError("The repository doesn't exist, or it is private and this Mac isn't signed in to it.")
            }
            throw ToolError(said.isEmpty ? "The repository didn't answer in time." : String(said.prefix(400)))
        }
        return r.out
    }

    // MARK: Installing

    public static let installable: [AgentClient] = [.claudeCode, .grokDesktop, .grokCLI, .antigravity]

    public func install(_ p: CatalogPlugin, from m: Marketplace, to c: AgentClient) throws {
        try AgentTools.checkName(p.name)
        switch c {
        case .claudeCode:
            // Confirming a command that a marketplace wants to run is left to Claude Code itself, so no `-y`.
            let known = m.isDirectory ? m.url : configured().first { $0.id == m.id }?.names[.claudeCode]
            let target = try known.map { ["\(p.name)@\($0)"] } ?? [p.name, "--marketplace", Marketplace.address(m.url)]
            try tools.run(.claude, ["plugin", "install"] + target + ["-s", "user", "--json"])
        case .grokCLI where !m.isDirectory:
            var name = configured().first { $0.id == m.id }?.names[.grokCLI]
            if name == nil {
                try add(m, to: .grokCLI)
                name = configured().first { $0.id == m.id }?.names[.grokCLI]
            }
            try tools.run(.grok, ["plugin", "install", name.map { "\(p.name)@\($0)" } ?? p.name, "--trust"])
        case .grokCLI, .antigravity, .grokDesktop:
            try withFiles(p) { dir in
                switch c {
                case .grokCLI: try tools.run(.grok, ["plugin", "install", dir.path, "--trust"])
                case .antigravity: try tools.run(.agy, ["plugin", "install", dir.path])
                default: try installLocally(p, dir)
                }
            }
        case .claudeDesktop, .grokBot, .codex, .geminiCLI, .openCode, .copilotCLI, .cline, .aider:
            throw ToolError("\(c.name) doesn't take plugins from marketplaces.")
        }
    }

    /// Grok Build has no install command; it loads what is in this folder.
    private func installLocally(_ p: CatalogPlugin, _ dir: URL) throws {
        let fm = FileManager.default
        if !["plugin.json", ".cursor-plugin/plugin.json"].contains(where: { fm.fileExists(atPath: dir.appendingPathComponent($0).path) }) {
            let m = dir.appendingPathComponent(".cursor-plugin")
            try fm.createDirectory(at: m, withIntermediateDirectories: true)
            let o = ["name": p.name, "description": p.detail, "version": p.version.isEmpty ? "0.0.0" : p.version]
            try JSONSerialization.data(withJSONObject: o, options: .prettyPrinted).write(to: m.appendingPathComponent("plugin.json"))
        }
        try tools.copyFolder(dir, into: "/.cursor/plugins/local", name: p.name, client: .grokDesktop)
    }

    private func withFiles(_ p: CatalogPlugin, _ use: (URL) throws -> Void) throws {
        guard !p.repo.isEmpty else { throw ToolError("This plugin can only be installed by Claude Code.") }
        let repo = try fetch(p.repo, p.ref)
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("agentmonitor-\(UUID())")
        // The folder's name becomes the plugin's name when it has no manifest.
        let work = temporary.appendingPathComponent("files/" + p.name)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temporary) }
        // The preview holds only the file list, and git would fetch its files one by one. This gets the same commit whole.
        let commit = String(decoding: try git(repo, ["rev-parse", "FETCH_HEAD"]), as: UTF8.self).trimmingCharacters(
            in: .whitespacesAndNewlines)
        let whole = temporary.appendingPathComponent("git").path
        _ = try git(whole, ["init", "-q", "--bare"])
        _ = try git(whole, ["fetch", "-q", "--depth", "1", "--no-tags", Marketplace.address(p.repo), commit])
        _ = try git(whole, ["--work-tree=" + work.path, "checkout", "-q", "FETCH_HEAD", "--", p.folder.isEmpty ? "." : p.folder])
        let from = p.folder.isEmpty ? work : work.appendingPathComponent(p.folder)
        let root = work.resolvingSymlinksInPath().path
        guard from.resolvingSymlinksInPath().path.hasPrefix(root) else {
            throw ToolError("The plugin's folder points outside its repository.")
        }
        guard let files = FileManager.default.enumerator(at: from, includingPropertiesForKeys: nil) else {
            throw ToolError("The plugin's folder can't be read.")
        }
        for case let u as URL in files {
            guard let to = try? FileManager.default.destinationOfSymbolicLink(atPath: u.path) else { continue }
            let end = URL(fileURLWithPath: to, relativeTo: u.deletingLastPathComponent()).standardizedFileURL.path
            guard end.hasPrefix(from.standardizedFileURL.path + "/") else {
                throw ToolError("The plugin has a link to a file outside its own folder, so it was not installed.")
            }
        }
        try use(from)
    }
}
