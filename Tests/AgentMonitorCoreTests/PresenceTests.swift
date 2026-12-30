import Foundation
import Testing

@testable import AgentMonitorCore

@Test func onlyAgentsWithFilesAreDetected() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("am-here-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }
    func make(_ p: String) throws {
        try FileManager.default.createDirectory(at: dir.appendingPathComponent(p), withIntermediateDirectories: true)
    }
    try make("")
    #expect(Presence.found(home: dir.path).isEmpty)
    try make(".gemini/antigravity")
    #expect(Presence.found(home: dir.path) == [.antigravity])
    try make(".gemini/tmp")
    try make(".claude")
    try make("Applications/Grok Bot.app")
    #expect(Presence.found(home: dir.path) == [.antigravity, .geminiCLI, .claudeCode, .grokBot])
}

/// Memory as macOS itself counts it, for a process that keeps still.
@Test func memoryMatchesTheSystem() throws {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/sleep")
    p.arguments = ["30"]
    try p.run()
    defer { p.terminate() }
    usleep(200_000)
    let pid = p.processIdentifier
    let mine = try #require(ProcessSampler().readings([pid])[pid])
    let r = try Program.run("/usr/bin/footprint", ["-p", "\(pid)", "-f", "bytes"], home: home, timeout: 20)
    let text = String(decoding: r.out, as: UTF8.self)
    let m = try #require(text.firstMatch(of: #/Footprint: (\d+) B/#), "\(text.prefix(300))")
    // Two readings a moment apart, so a page or two may differ.
    #expect(abs(Double(m.1)! - Double(mine)) <= 65536)
}

@Test func aProgramsOutputIsReadInFullAndASlowOneIsStopped() throws {
    // More than a pipe holds, on both at once.
    let r = try Program.run("/bin/sh", ["-c", "head -c 300000 /dev/zero >&2; head -c 200000 /dev/zero; exit 3"], home: home)
    #expect(r.status == 3 && r.out.count == 200_000 && r.err.count == 300_000)
    let started = Date()
    #expect(try Program.run("/bin/sleep", ["20"], home: home, timeout: 0.3).status == SIGTERM)
    #expect(Date().timeIntervalSince(started) < 10)
}

@Suite struct AgentVersionTests {
    @Test func versionsAreComparedAsNumbers() {
        #expect(AgentVersions.isNewer("2.1.100", than: "2.1.99") && AgentVersions.isNewer("2.0.0", than: ""))
        #expect(!AgentVersions.isNewer("2.1.358", than: "2.1.358") && !AgentVersions.isNewer("2.1.9", than: "2.1.10"))
        #expect(!AgentVersions.isNewer("unknown", than: "2.1.358"))
    }

    @Test func npmsAnswerGivesTheVersionOfTheChosenChannel() {
        let tags = Data(#"{"stable":"2.1.352","latest":"2.1.358","next":"2.1.360-beta.1"}"#.utf8)
        #expect(AgentVersions.published(tags) == "2.1.358" && AgentVersions.published(tags, isStable: true) == "2.1.352")
        #expect(AgentVersions.published(Data(#"{"latest":"1.0.129"}"#.utf8), isStable: true) == "1.0.129")
        for bad in ["[]", "", #"{"latest":"<b>9.9.9</b>"}"#, #"{"latest":"2.0.0-beta.1"}"#] {
            #expect(AgentVersions.published(Data(bad.utf8)) == nil)
        }
        #expect(
            AgentVersions.address("@openai/codex").absoluteString == "https://registry.npmjs.org/-/package/@openai%2fcodex/dist-tags")
    }

    @Test func theInstalledVersionIsFoundWithoutRunningTheAgent() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        func command(_ name: String, at path: String) throws {
            let file = dir.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: dir.appendingPathComponent("bin"), withIntermediateDirectories: true)
            // It would fail the test by leaving a file.
            try Data("#!/bin/sh\ntouch '\(dir.path)/ran'".utf8).write(to: file)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
            try FileManager.default.createSymbolicLink(at: dir.appendingPathComponent("bin/\(name)"), withDestinationURL: file)
        }
        try command("claude", at: "claude/versions/2.1.358")
        // The version of Node.js in the path is not the agent's.
        try command("codex", at: "node/20.1.0/lib/node_modules/@openai/codex/bin/codex.js")
        try Data(#"{"version": "0.50.2"}"#.utf8).write(
            to: dir.appendingPathComponent("node/20.1.0/lib/node_modules/@openai/codex/package.json"))
        try command("copilot", at: "Caskroom/copilot-cli/1.4.0/copilot")
        try command("opencode", at: "somewhere/opencode")
        let found = AgentVersions.installed(folders: [dir.path + "/bin"])
        #expect(found == [.claudeCode: "2.1.358", .codex: "0.50.2", .copilotCLI: "1.4.0"])
        #expect(!FileManager.default.fileExists(atPath: dir.path + "/ran"))
    }
}
