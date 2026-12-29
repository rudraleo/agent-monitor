import Foundation
import Testing

@testable import AgentMonitorCore

@Test func onlyAgentsWithFilesAreDetected() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("am-here-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }
    func make(_ p: String) throws { try FileManager.default.createDirectory(at: dir.appendingPathComponent(p), withIntermediateDirectories: true) }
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
    let pid = p.processIdentifier, mine = try #require(ProcessSampler().readings([pid])[pid])
    let r = try Program.run("/usr/bin/footprint", ["-p", "\(pid)", "-f", "bytes"], home: home, timeout: 20), text = String(decoding: r.out, as: UTF8.self)
    let m = try #require(text.firstMatch(of: #/Footprint: (\d+) B/#), "\(text.prefix(300))")
    // Two readings a moment apart, so a page or two may differ.
    #expect(abs(Double(m.1)! - Double(mine)) <= 65536)
}
