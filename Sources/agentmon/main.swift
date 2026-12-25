import AgentMonitorCore
import Foundation

// Headless check of the data layer. Prints totals and structure, never conversation text.
let args = CommandLine.arguments.dropFirst()
let dbPath = ProcessInfo.processInfo.environment["AGENTMON_DB"].map { URL(fileURLWithPath: $0) }
let store = try Store(url: dbPath ?? Store.defaultURL)

switch args.first ?? "status" {
case "index":
    let t = Date()
    var lastPrint = Date.distantPast
    let p = try Indexer(store: store).update { p in
        if Date().timeIntervalSince(lastPrint) > 2 {
            lastPrint = Date()
            print("\(p.filesLeft) files, \(p.bytesLeft / 1_000_000) MB left")
        }
    }
    print(String(format: "Indexed in %.1f s, %d failures", Date().timeIntervalSince(t), p.failures.count))
    for (f, e) in p.failures.prefix(5) { print(" ", f, e) }
case "status":
    let sampler = ProcessSampler()
    _ = sampler.sample()
    Thread.sleep(forTimeInterval: 1)
    let live = Live.join(sessions: try store.sessions(), processes: sampler.sample())
    for s in live.sessions.prefix(25) {
        print(
            s.status.rawValue.padding(toLength: 8, withPad: " ", startingAt: 0),
            s.client.name.padding(toLength: 12, withPad: " ", startingAt: 0),
            s.nativeID.prefix(8), s.model, "ctx \(s.contextTokens)/\(s.contextWindow)",
            "calls \(s.toolCalls) err \(s.toolErrors) sub \(s.subagents) compact \(s.compactions)",
            s.cost.map { String(format: "$%.2f", $0) } ?? "no price",
            s.pid.map { String(format: "pid %d %.0f%% %d MB", $0, s.cpu, s.memory / 1_048_576) } ?? "")
    }
    print("\nProcesses")
    for c in AgentClient.allCases {
        let ps = live.processes.filter { $0.client == c }
        guard !ps.isEmpty else { continue }
        print(
            String(
                format: "%@: %d processes, %.1f%% CPU, %d MB, %.2f W", c.name, ps.count,
                ps.reduce(0) { $0 + $1.cpu }, ps.reduce(0) { $0 + $1.memory } / 1_048_576,
                ps.reduce(0) { $0 + $1.watts }))
    }
case "context":
    for s in try store.sessions().prefix(4) {
        guard let c = try store.context(session: s.id) else { continue }
        print(s.client.name, s.nativeID.prefix(8), c.total, "of", c.window)
        for x in c.slices { print("  ", x.name, x.tokens, x.detail) }
    }
case "listen":
    // Prints what arrives on a test socket, to check the hook command end to end.
    let l = try HookListener(path: args.dropFirst().first ?? HookListener.defaultPath) { r in
        print(r.type, r.session, r.message)
        exit(0)
    }
    print("listening")
    fflush(stdout)
    withExtendedLifetime(l) { Thread.sleep(forTimeInterval: 20) }
    print("nothing arrived")
case "extensions":
    // Counts for each agent, or every entry of one kind: `agentmon extensions [kind]`.
    for c in ExtensionInventory.clients {
        let start = Date(), all = ExtensionInventory().load(c)
        let counts = ExtensionKind.allCases.compactMap { k in let n = all.filter { $0.kind == k }.count; return n > 0 ? "\(n) \(k.rawValue)" : nil }
        print("\(c.name): \(counts.joined(separator: ", "))  [\(Int(Date().timeIntervalSince(start) * 1000)) ms]")
        for e in all where e.kind.rawValue == args.dropFirst().first {
            print("  ", e.name, e.enabled.map { $0 ? "on" : "off" } ?? "-", "|", e.origin, "|", e.detail.prefix(110))
        }
    }
default:
    print("usage: agentmon [index|status|context|extensions [kind]|listen [socket]]")
}
