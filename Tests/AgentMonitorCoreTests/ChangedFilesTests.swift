import Foundation
import Testing

@testable import AgentMonitorCore

@Suite struct ChangedFilesTests {
    private func call(_ tool: String, _ preview: String, title: String = "") -> EventRow {
        EventRow(
            id: 1, session: "s", agent: "", ts: .now, kind: .tool, tool: tool, title: title, preview: preview, result: "", status: "ok",
            decision: "", durationMS: nil, path: "", offset: 0, length: 0, resultOffset: 0, resultLength: 0)
    }

    @Test func filesAreFoundInEveryAgentsCalls() {
        func paths(_ tool: String, _ text: String) -> [String] { Store.paths(call(tool, text)) { "" } }
        #expect(paths("Edit", #"{"file_path":"/w/a.swift","new_string":"x"}"#) == ["/w/a.swift"])
        #expect(paths("edit", #"{"filePath":"b.ts"}"#) == ["b.ts"])
        #expect(paths("write_to_file", #"{"TargetFile":"file:///w/c%20d.md"}"#).map { Store.whole($0, in: "/w") } == ["/w/c d.md"])
        #expect(paths("str_replace_editor", #"{"command":"view","path":"/w/a"}"#).isEmpty)
        #expect(
            paths("apply_patch", #"{"input":"*** Begin Patch\n*** Update File: src/x.py\n@@\n*** Add File: y.py\n+1\n*** End Patch"}"#) == [
                "src/x.py", "y.py",
            ])
        #expect(Store.whole("src/../x.py", in: "/w") == "/w/x.py" && Store.whole("~/n", in: "/w") == home + "/n")
        // A long call is cut short; the whole of it is read for the names.
        let cut = Writer.clip(#"{"content":""# + String(repeating: "x", count: 3000))
        #expect(Store.paths(call("Write", cut, title: "/w/long.txt")) { "" } == ["/w/long.txt"])
        #expect(Store.paths(call("write", cut, title: "xx")) { #"{"path":"/w/z"}"# } == ["/w/z"])
    }

    @Test func differencesSinceTheSessionBegan() throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("am-git-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        func git(_ args: String..., date: Int = 1_766_200_000) throws {
            let r = try Program.run(
                "/usr/bin/git",
                ["-C", dir.path, "-c", "user.name=t", "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false"] + args,
                home: dir.path,
                extra: ["GIT_AUTHOR_DATE": "\(date) +0000", "GIT_COMMITTER_DATE": "\(date) +0000"])
            #expect(r.status == 0, "\(String(decoding: r.err, as: UTF8.self))")
        }
        func write(_ name: String, _ text: String) throws {
            try text.write(to: dir.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
        try git("init", "-q")
        try write("a.txt", "one\ntwo\n")
        try write("same.txt", "same\n")
        try git("add", ".")
        try git("commit", "-qm", "first")
        try write("a.txt", "one\n2\n")
        try git("commit", "-qam", "second", date: 1_766_300_000)
        try write("new.txt", "hello\n")
        // Settings an agent could have planted must not run anything.
        let mark = dir.path + "/ran"
        for k in ["core.fsmonitor", "diff.external", "core.pager"] { try git("config", k, "touch \(mark)") }

        let g = try #require(GitWork(folder: dir.path, since: Date(timeIntervalSince1970: 1_766_250_000)))
        #expect(g.files().map { ($0 as NSString).lastPathComponent } == ["a.txt", "new.txt"])
        // The same file reached through a link is not listed again.
        let link = NSTemporaryDirectory() + "am-link-\(UUID().uuidString)"
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: g.root)
        defer { try? FileManager.default.removeItem(atPath: link) }
        #expect(g.files(besides: [link + "/a.txt"]).map { ($0 as NSString).lastPathComponent } == ["new.txt"])
        #expect(g.diff(dir.path + "/a.txt")?.hasSuffix("\n one\n-two\n+2\n") == true)
        #expect(g.diff(dir.path + "/new.txt")?.hasSuffix("+hello\n") == true)
        #expect(g.diff(dir.path + "/same.txt") == nil && g.diff("/etc/hosts") == nil)
        try FileManager.default.removeItem(at: dir.appendingPathComponent("same.txt"))
        #expect(g.diff(dir.path + "/same.txt")?.hasSuffix("-same\n") == true)
        // With a filter of its own, only commits are listed, and the filter stays unused.
        try git("config", "filter.x.clean", "touch \(mark)")
        try write(".gitattributes", "* filter=x\n")
        try write("a.txt", "3\n")
        #expect(g.files().map { ($0 as NSString).lastPathComponent } == ["a.txt"])
        #expect(g.diff(dir.path + "/a.txt")?.contains("+3") == true)
        #expect(!FileManager.default.fileExists(atPath: mark))
        // Before the first commit, everything is new. A plain folder has no history.
        #expect(GitWork(folder: dir.path, since: Date(timeIntervalSince1970: 1_500_000_000))?.base == nil)
        #expect(GitWork(folder: "/usr", since: .now) == nil)
    }
}
