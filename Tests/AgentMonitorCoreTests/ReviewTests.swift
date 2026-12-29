import Foundation
import Testing

@testable import AgentMonitorCore

private func temporary(_ name: String) throws -> URL {
    // The real path, so it compares equal to what a folder lookup returns.
    let u = URL(fileURLWithPath: "/private/tmp/am-\(name)-\(UUID().uuidString.prefix(8))")
    try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
    return u
}
private func write(_ s: String, _ u: URL) throws {
    try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(s.utf8).write(to: u)
}

@Suite struct ReviewFixTests {
    @Test func databaseFilesArePrivate() throws {
        let dir = try temporary("private")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try Store(url: dir.appendingPathComponent("h.sqlite"))
        try store.record([FiredAlert(ts: .now, kind: .cpu, key: "k", session: nil, title: "t", body: "")])
        let files = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        #expect(files.contains("h.sqlite") && files.contains("conversations.sqlite"))
        for f in files {
            let mode = try #require(FileManager.default.attributesOfItem(atPath: dir.path + "/" + f)[.posixPermissions] as? Int)
            #expect(mode == 0o600, "\(f)")
        }
    }

    @Test func aProjectsFolderIsFoundFromItsName() throws {
        let dir = try temporary("folders")
        defer { try? FileManager.default.removeItem(at: dir) }
        for f in ["work/my-app", "work/my/other", "work/site.v2/web_ui", "Documents/a.b"] {
            try FileManager.default.createDirectory(at: dir.appendingPathComponent(f), withIntermediateDirectories: true)
        }
        func find(_ s: String) -> String? { CursorAdapter.folder(named: s, in: dir.path).map { String($0.dropFirst(dir.path.count + 1)) } }
        #expect(find("work-my-app") == "work/my-app" && find("work-my-other") == "work/my/other")
        #expect(find("work-site-v2-web-ui") == "work/site.v2/web_ui")
        #expect(find("work-gone") == nil && find("") == nil)
        // Not listed, so macOS never asks for access.
        #expect(find("Documents-a-b") == nil)
        #expect(CursorAdapter.folder(ofTranscript: "/x/y.jsonl") == nil)
    }

    @Test func aSlowSenderDoesNotHoldUpOthers() async throws {
        let dir = try temporary("slow")
        defer { try? FileManager.default.removeItem(at: dir) }
        let (events, sink) = AsyncStream.makeStream(of: HookEvent.self)
        let path = dir.path + "/s.sock", l = try HookListener(path: path) { sink.yield($0) }
        defer { l.stop() }
        func connected() -> Int32 {
            var a = sockaddr_un()
            a.sun_family = sa_family_t(AF_UNIX)
            withUnsafeMutableBytes(of: &a.sun_path) { $0.copyBytes(from: Array(path.utf8)) }
            let s = socket(AF_UNIX, SOCK_STREAM, 0)
            let ok = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(s, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
            #expect(ok == 0)
            return s
        }
        let silent = connected()
        defer { close(silent) }
        let started = Date(), quick = connected()
        let text = Array(#"{"hook_event_name":"Notification","notification_type":"permission_prompt","session_id":"q"}"#.utf8)
        #expect(Darwin.write(quick, text, text.count) == text.count)
        close(quick)
        var it = events.makeAsyncIterator()
        guard case .attention(let r) = await it.next() else { Issue.record("nothing arrived"); return }
        #expect(r.session == "claudeCode:q" && Date().timeIntervalSince(started) < 1)
    }

    /// Real rsync, with a folder in place of the other computer.
    @Test func copiesEveryAgentsConversationsAndNothingElse() throws {
        let dir = try temporary("remote")
        defer { try? FileManager.default.removeItem(at: dir) }
        let far = dir.appendingPathComponent("far"), agy = ".gemini/antigravity-cli/brain/a1/.system_generated/logs/"
        let wanted = [agy + "transcript_full.jsonl", ".cursor/projects/Users-me-app/agent-transcripts/c1/c1.jsonl", ".codex/sessions/2026/12/29/rollout-2026-12-29T10-00-00-0194aaaa-bbbb-7ccc-8ddd-eeeeffff0001.jsonl"]
        let secret = [".gemini/oauth_creds.json", ".gemini/antigravity-cli/state.jsonl", ".gemini/tmp/transcript_full.jsonl", agy + "other.jsonl", ".cursor/projects/Users-me-app/terminals/t.jsonl", ".cursor/projects/Users-me-app/agent-transcripts/c1/key.pem"]
        for f in wanted + secret { try write("{}\n", far.appendingPathComponent(f)) }
        let rsync = dir.appendingPathComponent("rsync")
        try write("#!/bin/bash\na=()\nfor x in \"$@\"; do case \"$x\" in me@far:*) a+=(\"\(far.path)/${x#me@far:}\");; -e|/usr/bin/ssh*) ;; *) a+=(\"$x\");; esac; done\nexec /usr/bin/rsync \"${a[@]}\"\n", rsync)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: rsync.path)
        let machines = Machines(root: dir.path + "/copies", rsync: rsync.path)
        var m = Machine()
        m.host = "me@far"
        try machines.sync(m)
        let root = machines.folder(m)
        let got = (FileManager.default.enumerator(atPath: root)?.allObjects as? [String] ?? []).filter { !$0.hasSuffix(".jsonl") ? $0.contains(".") && !$0.hasSuffix(".system_generated") && !$0.hasSuffix("logs") : true }
        #expect(Set(got) == ["antigravity/antigravity-cli/brain/a1/.system_generated/logs/transcript_full.jsonl", "cursor/Users-me-app/agent-transcripts/c1/c1.jsonl", "codex/2026/12/29/rollout-2026-12-29T10-00-00-0194aaaa-bbbb-7ccc-8ddd-eeeeffff0001.jsonl"])
        #expect(machines.adapters([m]).flatMap { $0.discover() }.map(\.client).sorted { $0.rawValue < $1.rawValue } == [.antigravity, .codex, .grokDesktop])
    }
}
