import AgentMonitorCore
import AgentMonitorGlance
import AppKit
import SwiftUI

/// Development aid: with AGENTMON_SNAPSHOT set to a folder, saves an image of each
/// page and session section, and one on-device answer, then quits. Does nothing otherwise.
@MainActor enum Snapshot {
    static func runIfAsked(nav: Navigation, model: AppModel, extensions x: ExtensionsModel) async {
        // AGENTMON_PAGE=<name> opens on that page and keeps the full pace, for measuring it.
        if AppModel.isTestRun, let p = ProcessInfo.processInfo.environment["AGENTMON_PAGE"].flatMap(Page.init(rawValue:)) { nav.page = p }
        guard let dir = ProcessInfo.processInfo.environment["AGENTMON_SNAPSHOT"] else { return }
        Appearance.applySaved()
        try? await Task.sleep(for: .seconds(6))
        // AGENTMON_SIZE=1728x1080 sets the window size.
        let wanted = (ProcessInfo.processInfo.environment["AGENTMON_SIZE"] ?? "1500x1500").split(separator: "x").compactMap { Double($0) }
        let size = wanted.count == 2 ? NSSize(width: wanted[0], height: wanted[1]) : NSSize(width: 1500, height: 1500)
        NSApp.windows.first { $0.title == "Agent Monitor" }?.setFrame(NSRect(origin: .zero, size: size), display: true)
        await webhooks(dir, model)
        await charts(dir)
        if ProcessInfo.processInfo.environment["AGENTMON_ONLY"] == "charts" { return NSApp.terminate(nil) }
        if !model.isEmpty { await model.showExampleBudgets() }
        for page in Page.allCases where page != .sessions {
            nav.page = page
            await save(dir, page.rawValue)
        }
        await extensions(dir, x)
        nav.page = .dashboard
        nav.paletteShown = true
        await save(dir, "Palette")
        nav.paletteShown = false
        await sheet(
            dir, "Palette-search",
            CommandPalette(query: "se").environment(model).environment(nav).environment(x).frame(width: 760, height: 620))
        await sheet(dir, "Settings", GeneralPage().environment(model).environment(QuickPanel()).frame(width: 560))
        await pressKeys(dir, nav)
        nav.page = .sessions
        nav.showsBoard = true
        await save(dir, "Board")
        nav.showsBoard = false
        UserDefaults.standard.set(true, forKey: "sessionsAsTree")
        nav.listsSubagents = Set(model.sessions.filter { $0.parent != nil }.map(\.id))
        await save(dir, "Hierarchy")
        UserDefaults.standard.set(false, forKey: "sessionsAsTree")
        await sheet(dir, "Launch", LaunchSheet().environment(model).environment(LiveRuns()))
        await liveRun(dir)
        await panels(dir, model, nav)
        if let e = x.items[.claudeCode]?.first(where: { $0.kind == .memory && $0.name == "MEMORY.md" }) {
            await sheet(dir, "Edit", TextFileSheet(item: e).environment(x))
        }
        await sheet(dir, "Preferences", PreferencesPanel().environment(x).padding(20).frame(width: 760))
        await sheet(dir, "Memory", AgentExtensionsView(client: .claudeCode, kind: .memory).environment(x).frame(width: 900, height: 700))
        await toolsAndSession(dir, nav)
        await askOnDevice(dir, model)
        NSApp.terminate(nil)
    }

    /// A webhook that works and one that does not.
    private static func webhooks(_ dir: String, _ model: AppModel) async {
        // AGENTMON_WEBHOOK=http://127.0.0.1:port/ adds a webhook to a stand-in server and sends it one of each alert.
        if AppModel.isTestRun, let s = ProcessInfo.processInfo.environment["AGENTMON_WEBHOOK"], let u = try? Webhook.address(s) {
            var good = Webhook()
            var bad = Webhook()
            (good.name, good.service, good.kinds) = ("My service", .other, Set(AlertKind.allCases))
            (bad.name, bad.service) = ("Team channel", .slack)
            try? await model.webhooks.save(good, address: u)
            try? await model.webhooks.save(bad, address: u.appendingPathComponent("gone"))
            model.webhooks.send(AlertKind.allCases.map { AlertEngine.example($0, settings: model.alertSettings) }, store: model.store)
            await sheet(dir, "Webhook-new", WebhookSheet(original: Webhook(), isNew: true).environment(model))
            await sheet(dir, "Webhook-edit", WebhookSheet(original: good, isNew: false).environment(model))
        }
    }

    /// Every agent's extensions, and a marketplace.
    private static func extensions(_ dir: String, _ x: ExtensionsModel) async {
        for c in x.clients {
            x.selection = .agent(c)
            await save(dir, "Extensions-\(c.name)")
        }
        // AGENTMON_MARKET=owner/repo also looks inside a marketplace.
        if let m = ProcessInfo.processInfo.environment["AGENTMON_MARKET"] {
            do { try await x.addMarketplace(m) } catch { print(error.localizedDescription) }
            await save(dir, "Extensions-marketplace")
            if case .marketplace(let id) = x.selection, let market = x.marketplaces.first(where: { $0.id == id }),
                let p = x.catalogs[id]?.plugins.first
            {
                await sheet(dir, "Sheet-install", InstallSheet(plugin: p, market: market).environment(x))
                // Only in a throwaway home folder: goes through a whole install and removal.
                if ProcessInfo.processInfo.environment["AGENTMON_HOME"] != nil {
                    var log: [String] = []
                    log.append("install \(await x.install(p, from: market, to: Marketplaces.installable)): \(x.notice?.text ?? "")")
                    log.append(
                        "installed in \(Marketplaces.installable.filter { x.isInstalled(p, from: x.marketplaces.first { $0.id == id }!, in: $0) }.map(\.name))"
                    )
                    await save(dir, "Extensions-installed")
                    for c in [AgentClient.claudeCode, .grokCLI, .antigravity] {
                        guard let e = x.items[c]?.first(where: { $0.name == p.name }) else { continue }
                        await x.setEnabled(e, false)
                        log.append(
                            "\(c.name) on: \(String(describing: x.items[c]?.first { $0.id == e.id }?.enabled)) \(x.notice?.text ?? "")")
                        await x.remove(e)
                        log.append("\(c.name) left: \(x.items[c]?.filter { $0.name == p.name }.count ?? -1) \(x.notice?.text ?? "")")
                    }
                    try? log.joined(separator: "\n").write(toFile: "\(dir)/flow.txt", atomically: true, encoding: .utf8)
                }
            }
            await sheet(dir, "Sheet-server", AddServerSheet(first: .grokCLI).environment(x))
            if let e = x.items[.claudeCode]?.first(where: { $0.actions.contains(.configure) }) {
                await sheet(dir, "Sheet-configure", ConfigureSheet(item: e).environment(x))
            }
        }
    }

    /// A short real conversation.
    private static func liveRun(_ dir: String) async {
        // AGENTMON_RUN=<folder> holds a short real conversation there, and says no to what it asks.
        if AppModel.isTestRun, let folder = ProcessInfo.processInfo.environment["AGENTMON_RUN"] {
            let runs = LiveRuns()
            var l = AgentLaunch(
                client: .claudeCode, folder: folder,
                prompt:
                    "Use the Write tool to create a.txt containing hi. If you may not, reply with one short sentence and a bullet list of two fruits."
            )
            (l.model, l.mode) = ("haiku", "manual")
            if let r = try? runs.start(l) {
                for _ in 0..<120 where r.questions.isEmpty { try? await Task.sleep(for: .milliseconds(250)) }
                await sheet(dir, "Run-asks", RunView(run: r).frame(width: 700, height: 520))
                if let q = r.questions.first { r.answer(q, allow: false) }
                for _ in 0..<120 where r.isBusy { try? await Task.sleep(for: .milliseconds(250)) }
                await sheet(dir, "Run-done", RunView(run: r).frame(width: 700, height: 520))
                runs.stopAll()
            }
        }
    }

    /// Settings, the menu bar panel, widgets and other small views.
    private static func panels(_ dir: String, _ model: AppModel, _ nav: Navigation) async {
        await sheet(dir, "Prices", PricesPage().environment(model).frame(width: 560))
        await sheet(dir, "Connect", ConnectPage().environment(model).frame(width: 560))
        await sheet(dir, "Self-check", SelfCheckPage().environment(model).frame(width: 560))
        await sheet(dir, "Menu", MenuPanel().environment(model).environment(nav))
        model.showExampleQuestion()
        await sheet(dir, "Menu-needs-you", MenuPanel().environment(model).environment(nav))
        await sheet(dir, "Quick-panel", QuickPanelView {}.environment(model).environment(nav))
        await sheet(dir, "Computers", MachinesPage().environment(model).frame(width: 560))
        await sheet(
            dir, "Widget",
            HStack(spacing: 24) {
                GlanceView(model.currentGlance, rows: 0).padding(16).frame(width: 170, height: 170).card(padding: 0, radius: 22)
                GlanceView(model.currentGlance, rows: 3).padding(16).frame(width: 364, height: 170).card(padding: 0, radius: 22)
                GlanceView(nil, rows: 0).padding(16).frame(width: 170, height: 170).card(padding: 0, radius: 22)
            }.padding(24))
        await sheet(dir, "Deliveries", DeliveriesSheet().environment(model))
        await sheet(
            dir, "Lions",
            HStack(spacing: 20) {
                ForEach(Array([Mood.asleep, .watching, .busy, .wantsYou, .worried, .proud].enumerated()), id: \.offset) {
                    LionView(mood: $1, gaze: Gaze(), still: true).frame(width: 128, height: 120)
                }
            }.padding(20))
        await sheet(
            dir, "Markdown",
            ScrollView {
                MarkdownView(
                    (try? String(contentsOfFile: ProcessInfo.processInfo.environment["AGENTMON_MARKDOWN"] ?? "", encoding: .utf8)) ?? ""
                ).padding(20)
            }.frame(width: 700, height: 760))
    }

    /// The lower part of the Tools page, and every section of a session.
    private static func toolsAndSession(_ dir: String, _ nav: Navigation) async {
        UserDefaults.standard.set("order", forKey: "toolsBelow")
        nav.page = .tools
        await save(dir, "Tools-order")
        UserDefaults.standard.set("risky", forKey: "toolsBelow")
        await save(dir, "Risky")
        nav.page = .sessions
        // AGENTMON_SESSION chooses the session to capture.
        if let s = ProcessInfo.processInfo.environment["AGENTMON_SESSION"] { nav.session = s }
        for tab in SessionDetail.Tab.allCases {
            UserDefaults.standard.set(tab.rawValue, forKey: "sessionTab")
            await save(dir, "Session-\(tab.rawValue)")
        }
    }

    /// One answer of the on-device model.
    private static func askOnDevice(_ dir: String, _ model: AppModel) async {
        var report = "available: \(OnDevice.unavailable ?? "yes")\n"
        let brief = Brief.overall(
            sessions: model.sessions, today: model.today, billing: model.todayBilling, tools: [], failures: [], models: [],
            cpu: model.now.cpu, memory: UInt64(model.now.memory))
        let start = Date()
        var answer = ""
        do {
            for try await t in OnDevice.answer(
                instructions: "Answer in one to three plain sentences using only the facts given.",
                prompt: "Facts:\n\(brief)\n\nQuestion: Which open session has cost the most, and how many sessions are waiting for me?")
            { answer = t }
        } catch { answer = OnDevice.explain(error) }
        report += "\(brief)\n\nanswer in \(Date().timeIntervalSince(start)) s: \(answer)\n"
        try? report.write(toFile: "\(dir)/ask.txt", atomically: true, encoding: .utf8)
    }

    /// The dashboard in every range, then with a pretend pointer over each row of charts.
    private static func charts(_ dir: String) async {
        for r in Range.allCases {
            UserDefaults.standard.set(r.rawValue, forKey: "dashboardRange")
            try? await Task.sleep(for: .seconds(2))
            await save(dir, "Dashboard-\(r.rawValue)")
        }
        guard let w = NSApp.windows.first(where: { $0.title == "Agent Monitor" }), let root = w.contentView?.superview else { return }
        // AGENTMON_POINTER=600,400;900,300 gives the places, counted from the top left of the window.
        let places = (ProcessInfo.processInfo.environment["AGENTMON_POINTER"] ?? "").split(separator: ";").map {
            $0.split(separator: ",").compactMap { Double($0) }
        }
        let frame = w.frame
        for (i, p) in places.enumerated() where p.count == 2 {
            w.setFrame(frame, display: true)
            let at = NSPoint(x: p[0], y: root.bounds.height - p[1])
            guard
                let e = NSEvent.mouseEvent(
                    with: .mouseMoved, location: at, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: w.windowNumber, context: nil, eventNumber: i, clickCount: 0, pressure: 0)
            else { continue }
            w.acceptsMouseMovedEvents = true
            w.sendEvent(e)
            func areas(_ v: NSView) -> [NSTrackingArea] { v.trackingAreas + v.subviews.flatMap(areas) }
            var asked = Set<ObjectIdentifier>()
            for a in areas(root) {
                guard let o = a.owner as? NSObject, asked.insert(ObjectIdentifier(o)).inserted,
                    o.responds(to: #selector(NSResponder.mouseMoved(with:)))
                else { continue }
                o.perform(#selector(NSResponder.mouseMoved(with:)), with: e)
            }
            await save(dir, "Pointer-\(i)")
        }
    }

    /// Uses the palette through the window's own key handling, as a person would.
    private static func pressKeys(_ dir: String, _ nav: Navigation) async {
        guard let w = NSApp.windows.first(where: { $0.title == "Agent Monitor" }) else { return }
        func press(_ s: String, code: UInt16 = 0, _ flags: NSEvent.ModifierFlags = []) async {
            guard
                let e = NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: w.windowNumber, context: nil, characters: s, charactersIgnoringModifiers: s, isARepeat: false,
                    keyCode: code)
            else { return }
            if flags.contains(.command) { _ = w.performKeyEquivalent(with: e) } else { w.sendEvent(e) }
            try? await Task.sleep(for: .milliseconds(250))
        }
        var log: [String] = []
        w.makeKeyAndOrderFront(nil)
        nav.page = .dashboard
        await press("k", code: 40, .command)
        log.append("command-K opens it: \(nav.paletteShown)")
        if !nav.paletteShown {
            nav.paletteShown = true
            try? await Task.sleep(for: .seconds(1))
        }
        for c in "usage" { await press(String(c)) }
        await press("\r", code: 36)
        log.append("typing usage and Return: \(nav.page.rawValue), open \(nav.paletteShown)")
        nav.paletteShown = true
        try? await Task.sleep(for: .seconds(1))
        for c in "board" { await press(String(c)) }
        await press("\u{F701}", code: 125, [.function, .numericPad])
        await press("\u{F700}", code: 126, [.function, .numericPad])
        await press("\r", code: 36)
        log.append("typing board, Down, Up, Return: \(nav.page.rawValue), board \(nav.showsBoard)")
        nav.paletteShown = true
        try? await Task.sleep(for: .seconds(1))
        await press("\u{1B}", code: 53)
        log.append("Escape closes it: \(!nav.paletteShown)")
        try? log.joined(separator: "\n").write(toFile: "\(dir)/keys.txt", atomically: true, encoding: .utf8)
    }

    private static func sheet(_ dir: String, _ name: String, _ view: some View) async {
        let w = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        w.contentView = NSHostingView(rootView: view.background(Color(nsColor: .windowBackgroundColor)))
        w.orderFront(nil)
        try? await Task.sleep(for: .seconds(3))
        w.setContentSize(w.contentView!.fittingSize)
        try? await Task.sleep(for: .milliseconds(300))
        if let v = w.contentView, let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) {
            v.cacheDisplay(in: v.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "\(dir)/\(name).png"))
        }
        w.close()
    }

    private static func save(_ dir: String, _ name: String) async {
        try? await Task.sleep(for: .seconds(2))
        guard let view = NSApp.windows.first(where: { $0.title == "Agent Monitor" })?.contentView?.superview,
            let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds)
        else { return }
        if name == Page.dashboard.rawValue {
            var found: [String] = []
            func walk(_ v: NSView) {
                if let s = v as? NSScrollView, let d = s.documentView {
                    found.append(
                        "content \(Int(d.frame.height)), visible \(Int(s.contentSize.height - s.contentInsets.top - s.contentInsets.bottom))"
                    )
                }
                v.subviews.forEach(walk)
            }
            walk(view)
            try? found.joined(separator: "\n").write(toFile: "\(dir)/scroll.txt", atomically: true, encoding: .utf8)
        }
        view.cacheDisplay(in: view.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "\(dir)/\(name).png"))
    }
}
