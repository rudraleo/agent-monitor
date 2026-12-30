import Foundation

/// A file a session worked on.
public struct ChangedFile: Identifiable, Sendable, Hashable {
    public var id: String { path }
    public let path: String
    /// The tool calls that changed it, oldest first. Empty when only git shows a change.
    public var calls: [EventRow] = []
    public var name: String { (path as NSString).lastPathComponent }
    public var last: Date? { calls.last?.ts }
    public init(path: String) { self.path = path }
}

extension Store {
    static let editTools: Set<String> = [
        "edit", "write", "multiedit", "notebookedit", "search_replace", "strreplace", "write_file", "replace", "replace_file_content",
        "multi_replace_file_content", "write_to_file", "create", "create_file", "edit_file", "edit_notebook", "str_replace",
        "str_replace_editor",
        "editedexistingfile", "newfilecreated", "filedeleted", "delete", "delete_file", "apply_patch", "patch",
    ]

    /// The files a session's own editing tools changed, latest first. A file changed by a command is not known here.
    public func changedFiles(_ s: SessionRow, ownOnly: Bool = false) throws -> [ChangedFile] {
        var f = EventFilter()
        (f.session, f.kinds, f.limit, f.ownOnly) = (s.id, [.tool], 20_000, ownOnly)
        var out: [String: ChangedFile] = [:]
        for e in try events(f).reversed()
        where Self.editTools.contains(e.tool.lowercased()) && e.status != "error" && e.decision != "Cancelled" {
            for p in Self.paths(e, full: { detail(e).input }) {
                let path = Self.whole(p, in: s.cwd)
                out[path, default: ChangedFile(path: path)].calls.append(e)
            }
        }
        return out.values.sorted { ($0.last ?? .distantPast, $0.path) > ($1.last ?? .distantPast, $1.path) }
    }

    static func whole(_ p: String, in folder: String) -> String {
        let q = p.hasPrefix("file://") ? URL(string: p)?.path ?? p : p.hasPrefix("~/") ? home + p.dropFirst() : p
        return ((q.hasPrefix("/") || folder.isEmpty ? q : folder + "/" + q) as NSString).standardizingPath
    }

    /// The files named by one call. A shortened record is only read in full when it has to be.
    static func paths(_ e: EventRow, full: () -> String) -> [String] {
        let isPatch = e.tool.lowercased().hasSuffix("patch")
        if !isPatch, e.title.hasPrefix("/"), Writer.isClipped(e.preview) { return [e.title] }
        let text = Writer.isClipped(e.preview) ? full() : e.preview
        let o = ((try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? JSON) ?? [:]
        guard o.str("command") != "view" else { return [] }
        for k in ["file_path", "filePath", "TargetFile", "target_file", "notebook_path", "AbsolutePath", "path"] where !o.str(k).isEmpty {
            return [o.str(k)]
        }
        let patch = ["input", "patchText", "patch"].map(o.str).first { !$0.isEmpty } ?? text
        let named = patch.matches(of: #/(?m)^\*\*\* (?:Add File|Update File|Delete File|Move to): (.+?)\s*$/#).map { String($0.1) }
        return named.isEmpty && !isPatch && !e.title.isEmpty && e.title == e.preview ? [e.title] : named
    }
}

/// Reads a project's git history. It never changes the project and never runs a program its settings name:
/// contents are compared in a folder of their own, where those settings don't apply.
public struct GitWork: Sendable {
    public let root: String
    /// The last commit before the session began; nil if there was none.
    public let base: String?

    // The one in /usr/bin offers to install the developer tools when they are missing, so it is not used.
    private static var program: String? {
        [
            "/opt/homebrew/bin/git", "/usr/local/bin/git", "/Library/Developer/CommandLineTools/usr/bin/git",
            "/Applications/Xcode.app/Contents/Developer/usr/bin/git",
        ]
        .first(where: FileManager.default.isExecutableFile)
    }
    private static func git(_ folder: String?, _ args: [String]) -> (status: Int32, out: Data)? {
        guard let program else { return nil }
        let safe = ["-c", "core.fsmonitor=false", "-c", "core.hooksPath=/dev/null", "--no-pager"]
        let r = try? Program.run(
            program, (folder.map { ["-C", $0] } ?? []) + safe + args, home: home,
            extra: ["GIT_OPTIONAL_LOCKS": "0", "GIT_NO_LAZY_FETCH": "1", "GIT_TERMINAL_PROMPT": "0", "GIT_LITERAL_PATHSPECS": "1"],
            timeout: 20)
        return r.map { ($0.status, $0.out) }
    }
    private static func text(_ folder: String, _ args: [String]) -> String? {
        git(folder, args).flatMap {
            $0.status == 0 ? String(decoding: $0.out, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) : nil
        }
    }

    /// Nil when the folder is not in a git project, or git is not installed.
    public init?(folder: String, since: Date = .now) {
        guard FileManager.default.fileExists(atPath: folder), let root = Self.text(folder, ["rev-parse", "--show-toplevel"]), !root.isEmpty
        else { return nil }
        self.root = root
        let b = Self.text(root, ["rev-list", "-1", "--before=\(Int(since.timeIntervalSince1970))", "HEAD"]) ?? ""
        base = b.isEmpty ? nil : b
    }

    private func list(_ args: [String]) -> [String] {
        guard let r = Self.git(root, args), r.status == 0 else { return [] }
        return r.out.split(separator: 0).map { root + "/" + String(decoding: $0, as: UTF8.self) }
    }

    /// One name for a file, as an agent may have reached its folder through a link, such as /tmp for /private/tmp.
    static func real(_ p: String) -> String {
        URL(fileURLWithPath: (p as NSString).deletingLastPathComponent).resolvingSymlinksInPath().path + "/"
            + (p as NSString).lastPathComponent
    }
    /// The files of `files()` that are not among these.
    public func files(besides known: some Sequence<String>) -> [String] {
        let have = Set(known.map(Self.real))
        return files().filter { !have.contains(Self.real($0)) }
    }

    /// Files that differ from `base`, in commits made since and in work not committed yet.
    public func files() -> [String] {
        var out = base.map { list(["diff-tree", "-r", "-z", "--name-only", "--no-renames", $0, "HEAD"]) } ?? []
        out += uncommitted() ?? []
        return Array(Set(out)).sorted()
    }

    /// Files changed, added or deleted since the last commit. Nil when that can't be found out safely.
    public func uncommitted() -> [String]? {
        // Comparing with files on disk runs any filter the project itself sets up, so then only commits are looked at.
        guard Self.git(root, ["config", "--local", "--includes", "--name-only", "--get-regexp", #"^filter\."#])?.status == 1 else {
            return nil
        }
        let staged = base == nil ? [] : list(["diff-index", "--cached", "-z", "--name-only", "--no-renames", "HEAD"])
        return Array(Set(list(["ls-files", "-z", "-m", "-d", "-o", "--exclude-standard"]) + staged)).sorted()
    }

    /// The name of the worktree, if the folder is an extra one of its project.
    public var worktree: String? {
        guard let own = Self.text(root, ["rev-parse", "--absolute-git-dir"]), own.contains("/worktrees/") else { return nil }
        return (root as NSString).lastPathComponent
    }

    /// Lines added and removed since `base`, in the usual form without its heading. Nil if there is no difference.
    public func diff(_ path: String) -> String? {
        let top = URL(fileURLWithPath: root).resolvingSymlinksInPath().path + "/"
        let file = Self.real(path)
        guard file.hasPrefix(top) else { return nil }
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("agentmon-diff-\(UUID().uuidString)")
        guard
            (try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]))
                != nil
        else { return nil }
        defer { try? FileManager.default.removeItem(at: tmp) }
        let old =
            base.flatMap { Self.git(root, ["cat-file", "blob", "\($0):\(file.dropFirst(top.count))"]) }.flatMap {
                $0.status == 0 ? $0.out : nil
            } ?? Data()
        let size = (try? FileManager.default.attributesOfItem(atPath: file)[.size] as? Int) ?? 0
        guard old.count < 5_000_000, size < 5_000_000 else { return "This file is too large to compare here." }
        let new = FileManager.default.contents(atPath: file) ?? Data()
        guard old != new, (try? old.write(to: tmp.appendingPathComponent("a"))) != nil,
            (try? new.write(to: tmp.appendingPathComponent("b"))) != nil,
            let r = Self.git(tmp.path, ["diff", "--no-index", "--no-ext-diff", "--no-textconv", "--no-color", "--", "a", "b"])
        else { return nil }
        let all = String(decoding: r.out, as: UTF8.self)
        guard let at = all.range(of: "\n@@") else { return all.contains("Binary files") ? "This is not a text file." : nil }
        return String(all[all.index(after: at.lowerBound)...])
    }
}
