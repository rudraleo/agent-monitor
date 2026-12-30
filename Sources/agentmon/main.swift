import AgentMonitorCore
import Foundation

// Answers questions about the history from the command line, and for agents over MCP.
let args = CommandLine.arguments.dropFirst()
let dbPath = ProcessInfo.processInfo.environment["AGENTMON_DB"].map { URL(fileURLWithPath: $0) }
let command = args.first ?? "status"

func fail(_ e: Error) -> Never {
    FileHandle.standardError.write(Data((e.localizedDescription + "\n").utf8))
    exit(1)
}

if command == "mcp" || Reports.all.contains(where: { $0.name == command }) {
    do {
        let history = try Store(reading: dbPath ?? Store.defaultURL)
        if command == "mcp" {
            let server = HistoryServer(store: history, includesText: args.contains("--with-text"))
            while let line = readLine() {
                if !line.isEmpty, let a = server.answer(Data(line.utf8)) { FileHandle.standardOutput.write(a + [10]) }
            }
            exit(0)
        }
        // The person at the keyboard can already read these files, so text is shown.
        var options: [String: Any] = [:]
        var rest = Array(args.dropFirst())
        var asJSON = false
        var asCSV = false
        while !rest.isEmpty {
            let a = rest.removeFirst()
            if a == "--json" {
                asJSON = true
            } else if a == "--csv" {
                asCSV = true
            } else if a.hasPrefix("--"), !rest.isEmpty {
                options[String(a.dropFirst(2))] = rest.removeFirst()
            } else {
                options[command == "conversation" ? "session" : "query"] = a
            }
        }
        let t = try Reports(store: history, includesText: true).run(command, options)
        if asJSON {
            print(String(decoding: try t.json, as: UTF8.self))
            exit(0)
        }
        if asCSV {
            FileHandle.standardOutput.write(t.csv)
            exit(0)
        }
        func cell(_ v: Any?) -> String {
            v == nil || v is NSNull ? "-" : String("\(v!)".replacingOccurrences(of: "\n", with: " ").prefix(60))
        }
        let widths = t.columns.map { c in max(c.count, t.rows.map { cell($0[c]).count }.max() ?? 0) }
        func line(_ v: [String]) {
            print(zip(v, widths).map { $0.padding(toLength: $1, withPad: " ", startingAt: 0) }.joined(separator: "  "))
        }
        line(t.columns)
        for r in t.rows { line(t.columns.map { cell(r[$0]) }) }
        exit(0)
    } catch { fail(error) }
}

func usage() {
    print(
        """
        Usage: agentmon <report> [--days 7] [--limit 25] [--json | --csv]

        """ + Reports.all.map { "  \($0.name.padding(toLength: 14, withPad: " ", startingAt: 0))\($0.about)" }.joined(separator: "\n") + """

              mcp           Lets an agent read these reports. Add --with-text to include conversations.
              check         Shows which agents were found and whether everything works.
              hooks         Shows which agents report when they need you. Add install or remove, and claude, grok or codex.

            More options: sessions --sort cost, usage --by project, search "text", conversation <session id>
            """)
}

if command == "hooks" {
    let names: [String: AgentClient] = ["claude": .claudeCode, "grok": .grokCLI, "codex": .codex]
    let rest = Array(args.dropFirst())
    let setup = HookSetup()
    do {
        if rest.count == 2, ["install", "remove"].contains(rest[0]), let c = names[rest[1]] {
            try setup.set(c, on: rest[0] == "install")
        } else if !rest.isEmpty {
            throw ToolError("Usage: agentmon hooks [install|remove claude|grok|codex]")
        }
        for (name, c) in names.sorted(by: { $0.key < $1.key }) { print("\(c.name) (\(name)): \(setup.isOn(c) ? "on" : "off")") }
        exit(0)
    } catch { fail(error) }
}

if command == "check" {
    do {
        let c = try SelfCheck.run(
            try Store(reading: dbPath ?? Store.defaultURL), home: ProcessInfo.processInfo.environment["AGENTMON_HOME"])
        // The tool sits beside the app's own program.
        print(
            c.report(appVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown version"), terminator: "")
        exit(0)
    } catch { fail(error) }
}

// The rest are checks of the data layer, used while developing.
// Opening the store can update the history, so anything else only gets the help.
guard ["index", "status", "context", "listen", "extensions"].contains(command) else {
    usage()
    exit(0)
}
do {
    let store = try Store(url: dbPath ?? Store.defaultURL)

    switch command {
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
        for n in FormatNotice.merged(p.unread + (try store.formatNotices(since: .distantPast))) { print(" ", n.title + ".", n.message) }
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
        let l = try HookListener(path: args.dropFirst().first ?? HookListener.defaultPath) { e in
            switch e {
            case .attention(let r): print(r.type, r.session, r.message)
            case .turn(let t): print(t.isWorking ? "working" : "idle", t.session)
            case .limits(let l): print(l.map { "\($0.client.name) \($0.window): \($0.used)%" }.joined(separator: "\n"))
            }
            exit(0)
        }
        print("listening")
        fflush(stdout)
        withExtendedLifetime(l) { Thread.sleep(forTimeInterval: 20) }
        print("nothing arrived")
    case "extensions":
        // Counts for each agent, or every entry of one kind: `agentmon extensions [kind]`.
        for c in ExtensionInventory.clients {
            let start = Date()
            let all = ExtensionInventory().load(c)
            let counts = ExtensionKind.allCases.compactMap { k in
                let n = all.filter { $0.kind == k }.count
                return n > 0 ? "\(n) \(k.rawValue)" : nil
            }
            print("\(c.name): \(counts.joined(separator: ", "))  [\(Int(Date().timeIntervalSince(start) * 1000)) ms]")
            for e in all where e.kind.rawValue == args.dropFirst().first {
                print("  ", e.name, e.enabled.map { $0 ? "on" : "off" } ?? "-", "|", e.origin, "|", e.detail.prefix(110))
            }
        }
    default: usage()
    }
} catch { fail(error) }
