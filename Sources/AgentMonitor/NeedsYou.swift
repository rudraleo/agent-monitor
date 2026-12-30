import AgentMonitorCore
import AppKit
import Carbon.HIToolbox
import SwiftUI

/// Sessions that wait for an answer, longest first, each with what it asks and a way to get there.
/// Answers are given in the agent itself: nothing here can allow a command.
struct NeedsYouList: View {
    @Environment(AppModel.self) private var model
    @Environment(Navigation.self) private var nav
    @AppStorage(HookNotice.hidden) private var noticeHidden = false
    var close: () -> Void = {}

    var body: some View {
        ForEach(model.waiting) { s in
            HStack(alignment: .top, spacing: 9) {
                Image(systemName: s.client.symbol).foregroundStyle(s.client.tint).frame(width: 16)
                VStack(alignment: .leading, spacing: 3) {
                    Text(s.title).font(.callout.weight(.semibold)).lineLimit(1)
                    if let q = model.questions[s.id], !q.text.isEmpty {
                        Text(q.text).font(.callout).lineLimit(4).fixedSize(horizontal: false, vertical: true)
                    }
                    HStack(spacing: 4) {
                        Text(s.project).lineLimit(1)
                        if let q = model.questions[s.id] {
                            Text("· waiting")
                            Text(q.since, style: .relative).monospacedDigit()
                        }
                    }
                    .font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 6)
                Button("Go to It") {
                    close()
                    Task { await Jump.go(to: s, nav: nav) }
                }
                .buttonStyle(.borderedProminent).controlSize(.small)
                .help("Bring the window this agent runs in to the front")
                .accessibilityLabel("Go to \(s.title)")
            }
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 8).fill(Palette.warning.opacity(0.14)))
        }
        if model.waiting.isEmpty, model.canTurnOnHook, !noticeHidden { HookNotice() }
    }
}

/// Without the hook nothing ever shows as needing the user, so say so where they would look.
struct HookNotice: View {
    static let hidden = "hookNoticeHidden"
    @AppStorage(hidden) private var isHidden = false
    @Environment(AppModel.self) private var model
    @State private var problem: String?
    var body: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Know when Claude Code needs you").font(.callout.weight(.medium))
                Text(
                    problem
                        ?? "This adds one hook to Claude Code's settings and keeps a backup. You can change this later in Settings > Connect."
                )
                .font(.caption).foregroundStyle(problem == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(Palette.critical))
                .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            Button("Not Now") { isHidden = true }.buttonStyle(.borderless).controlSize(.small)
            Button("Turn On") { Task { problem = await model.setHook(.claudeCode, on: true) } }.controlSize(.small)
        }
        .padding(10).background(RoundedRectangle(cornerRadius: 8).fill(.quaternary.opacity(0.4)))
    }
}

/// The part of Settings > Connect that adds the hooks.
struct HooksSection: View {
    @Environment(AppModel.self) private var model
    @State private var problems: [AgentClient: String] = [:]
    @State private var limitsProblem: String?
    var body: some View {
        Section {
            ForEach(HookSetup.clients.filter(model.agentsPresent.contains)) { c in
                Toggle(
                    isOn: Binding(get: { model.hooksOn.contains(c) }, set: { on in Task { problems[c] = await model.setHook(c, on: on) } })
                ) {
                    Text(c.name)
                    if let p = problems[c] { Text(p).foregroundStyle(Palette.critical) } else if let n = note(c) { Text(n) }
                }
            }
            if model.agentsPresent.isEmpty { Text("No agent that can report this was found on this Mac.").foregroundStyle(.secondary) }
            if model.agentsPresent.contains(.claudeCode) {
                Toggle(isOn: Binding(get: { model.readsLimits }, set: { on in Task { limitsProblem = await model.setReadsLimits(on) } })) {
                    Text("Claude plan limits")
                    if let p = limitsProblem {
                        Text(p).foregroundStyle(Palette.critical)
                    } else {
                        Text("Reads them through Claude Code's status line. What yours shows stays the same.")
                    }
                }
            }
        } header: {
            Text("Know when agents need you")
        } footer: {
            Text(
                "Adds a hook to each agent's own settings, after making a backup. It tells this app when the agent waits for an answer. It can't answer for you. Sessions that are already open may need a restart."
            )
            .font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
        }
        .task { await model.checkHooks() }
    }
    private func note(_ c: AgentClient) -> String? {
        switch c {
        case .grokCLI: "Also reports when a turn starts and ends. Works in folders you trust in Grok."
        case .codex: "Also reports when a turn starts and ends. Codex asks you to approve it first: type /hooks there."
        default: nil
        }
    }
}

// MARK: Going to the agent

@MainActor enum Jump {
    /// Brings the agent's own window forward, and its tab in Terminal and iTerm. If it has none, opens the session here.
    /// Returns whether it has one.
    @discardableResult
    static func go(to s: SessionRow, nav: Navigation) async -> Bool {
        guard s.machine.isEmpty, let pid = s.pid, let app = app(of: pid), let url = app.bundleURL else {
            nav.open(session: s.id)
            nav.showMain()
            return false
        }
        let how = NSWorkspace.OpenConfiguration()
        how.activates = true
        _ = try? await NSWorkspace.shared.openApplication(at: url, configuration: how)
        guard let id = app.bundleIdentifier, let tty = ProcessPlace.terminal(pid), let script = script(id, tty) else { return true }
        // macOS asks the user once, which can take a while, so not on the main thread. A no still leaves the app in front.
        guard await offMain({ mayControl(id) }) else { return true }
        var problem: NSDictionary?
        NSAppleScript(source: script)?.executeAndReturnError(&problem)
        return true
    }

    /// The app a process runs in. Some agents run in a helper that has come loose from its app.
    static func app(of pid: Int32) -> NSRunningApplication? {
        func hasWindows(_ a: NSRunningApplication) -> Bool { a.activationPolicy == .regular && a != .current }
        if let a = ProcessPlace.ancestors(pid).lazy.compactMap({ NSRunningApplication(processIdentifier: $0) }).first(where: hasWindows) {
            return a
        }
        if let a = NSWorkspace.shared.runningApplications.first(where: {
            hasWindows($0) && ProcessPlace.isUnderHelper(pid, of: $0.executableURL?.lastPathComponent ?? "")
        }) {
            return a
        }
        return ProcessPlace.startedBy(pid).flatMap {
            NSRunningApplication.runningApplications(withBundleIdentifier: $0).first(where: hasWindows)
        }
    }

    nonisolated private static func mayControl(_ bundle: String) -> Bool {
        let target = NSAppleEventDescriptor(bundleIdentifier: bundle)
        guard let d = target.aeDesc else { return false }
        return AEDeterminePermissionToAutomateTarget(d, typeWildCard, typeWildCard, true) == noErr
    }

    /// `tty` is always /dev/ttys and digits.
    static func script(_ bundle: String, _ tty: String) -> String? {
        switch bundle {
        case "com.apple.Terminal":
            """
            with timeout of 3 seconds
              tell application id "com.apple.Terminal"
                repeat with w in windows
                  repeat with t in tabs of w
                    if tty of t is "\(tty)" then
                      set selected of t to true
                      set index of w to 1
                      return
                    end if
                  end repeat
                end repeat
              end tell
            end timeout
            """
        case "com.googlecode.iterm2":
            """
            with timeout of 3 seconds
              tell application id "com.googlecode.iterm2"
                repeat with w in windows
                  repeat with t in tabs of w
                    repeat with s in sessions of t
                      if tty of s is "\(tty)" then
                        select w
                        select t
                        select s
                        return
                      end if
                    end repeat
                  end repeat
                end repeat
              end tell
            end timeout
            """
        default: nil
        }
    }
}

// MARK: The shortcut

struct Shortcut: Codable, Equatable {
    var key: UInt32, modifiers: UInt32, label: String
    static let standard = Shortcut(key: UInt32(kVK_ANSI_N), modifiers: UInt32(controlKey | optionKey | cmdKey), label: "⌃⌥⌘N")

    init(key: UInt32, modifiers: UInt32, label: String) { (self.key, self.modifiers, self.label) = (key, modifiers, label) }

    /// Nil unless Command or Control is held, so ordinary typing can't be taken over.
    init?(_ e: NSEvent) {
        let f = e.modifierFlags
        guard f.contains(.command) || f.contains(.control), let c = e.charactersIgnoringModifiers?.uppercased(),
            let first = c.unicodeScalars.first
        else { return nil }
        let name: String
        if let n = Self.names[Int(e.keyCode)] { name = n } else if first.value > 32, first.value < 0xF700 { name = c } else { return nil }
        var m = 0
        var s = ""
        if f.contains(.control) {
            m |= controlKey
            s += "⌃"
        }
        if f.contains(.option) {
            m |= optionKey
            s += "⌥"
        }
        if f.contains(.shift) {
            m |= shiftKey
            s += "⇧"
        }
        if f.contains(.command) {
            m |= cmdKey
            s += "⌘"
        }
        self.init(key: UInt32(e.keyCode), modifiers: UInt32(m), label: s + name)
    }
    private static let names = [
        kVK_Space: "Space", kVK_Return: "↩", kVK_LeftArrow: "←", kVK_RightArrow: "→", kVK_UpArrow: "↑", kVK_DownArrow: "↓",
    ]
}

/// One shortcut that works in every app, and the small window it opens.
@MainActor @Observable final class QuickPanel {
    private static let setting = "needsYouShortcut"
    private(set) var shortcut: Shortcut?
    private(set) var problem: String?
    @ObservationIgnored private var hotKey: EventHotKeyRef?
    @ObservationIgnored private var handler: EventHandlerRef?
    @ObservationIgnored private var panel: NSPanel?
    @ObservationIgnored private var content: (() -> AnyView)?

    /// Called once the app is up.
    func start(_ content: @escaping () -> AnyView) {
        guard self.content == nil, !AppModel.isTestRun else { return }
        self.content = content
        var pressed = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(
            GetApplicationEventTarget(),
            { _, _, me in
                guard let me else { return noErr }
                let panel = Unmanaged<QuickPanel>.fromOpaque(me).takeUnretainedValue()
                MainActor.assumeIsolated { panel.toggle() }
                return noErr
            }, 1, &pressed, Unmanaged.passUnretained(self).toOpaque(), &handler)
        // Nothing saved means the usual one; an empty value means it was turned off.
        guard let saved = UserDefaults.standard.data(forKey: Self.setting) else { return register(.standard) }
        register(try? JSONDecoder().decode(Shortcut.self, from: saved))
    }

    func set(_ s: Shortcut?) {
        register(s)
        guard problem == nil else { return }
        UserDefaults.standard.set(s.flatMap { try? JSONEncoder().encode($0) } ?? Data(), forKey: Self.setting)
    }

    /// Lets go of the shortcut while a new one is typed.
    func pause() {
        if let hotKey { UnregisterEventHotKey(hotKey) }
        hotKey = nil
    }
    func resume() { register(shortcut) }

    private func register(_ s: Shortcut?) {
        pause()
        problem = nil
        guard let s else {
            shortcut = nil
            return
        }
        let status = RegisterEventHotKey(
            s.key, s.modifiers, EventHotKeyID(signature: OSType(0x4147_4D4E), id: 1), GetApplicationEventTarget(), 0, &hotKey)
        if status == noErr {
            shortcut = s
        } else {
            problem = "\(s.label) is already used by another app."
            hotKey = nil
            if let old = shortcut, old != s {
                RegisterEventHotKey(
                    old.key, old.modifiers, EventHotKeyID(signature: OSType(0x4147_4D4E), id: 1), GetApplicationEventTarget(), 0, &hotKey)
            }
        }
    }

    func toggle() {
        if let panel, panel.isVisible { return close() }
        guard let content else { return }
        let p =
            panel
            ?? KeyPanel(
                contentRect: .zero, styleMask: [.titled, .closable, .fullSizeContentView, .nonactivatingPanel], backing: .buffered,
                defer: true)
        panel = p
        p.title = "Needs you"
        p.titleVisibility = .hidden
        p.titlebarAppearsTransparent = true
        p.level = .floating
        p.isReleasedWhenClosed = false
        p.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        let host = NSHostingController(rootView: content())
        host.sizingOptions = .preferredContentSize
        p.contentViewController = host
        p.setContentSize(host.view.fittingSize)
        if let screen = NSScreen.main?.visibleFrame {
            p.setFrameTopLeftPoint(NSPoint(x: screen.midX - p.frame.width / 2, y: screen.maxY - screen.height * 0.18))
        }
        p.makeKeyAndOrderFront(nil)
    }
    func close() {
        panel?.orderOut(nil)
        panel?.contentViewController = nil
    }

    /// Takes keys without bringing the whole app forward, and closes with Escape.
    private final class KeyPanel: NSPanel {
        override var canBecomeKey: Bool { true }
        override func cancelOperation(_ sender: Any?) { orderOut(nil) }
        override func resignKey() {
            super.resignKey()
            orderOut(nil)
        }
    }
}

/// What the shortcut opens.
struct QuickPanelView: View {
    @Environment(AppModel.self) private var model
    @Environment(Navigation.self) private var nav
    let close: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(
                model.waiting.isEmpty
                    ? "Nothing needs you" : model.waiting.count == 1 ? "1 session needs you" : "\(model.waiting.count) sessions need you"
            ).font(.headline)
            if model.waiting.isEmpty {
                Text(
                    model.working == 0
                        ? "No agents are working." : model.working == 1 ? "1 agent is working." : "\(model.working) agents are working."
                ).foregroundStyle(.secondary)
            }
            NeedsYouList(close: close)
            HStack {
                Button("Open Agent Monitor") {
                    close()
                    nav.showMain()
                }
                Spacer()
                Text("Esc to close").font(.caption).foregroundStyle(.tertiary)
            }
            .controlSize(.small)
        }
        .padding(16).frame(width: 460)
    }
}

/// Shows the shortcut and records a new one.
struct ShortcutRow: View {
    @Environment(QuickPanel.self) private var quick
    @State private var monitor: Any?
    var body: some View {
        LabeledContent {
            HStack {
                Button(monitor != nil ? "Type a shortcut…" : quick.shortcut?.label ?? "Set…") { monitor == nil ? record() : stop() }
                if quick.shortcut != nil, monitor == nil { Button("Turn Off") { quick.set(nil) } }
            }
        } label: {
            Text("Show what needs you")
            if let p = quick.problem { Text(p).foregroundStyle(Palette.critical) } else { Text("A shortcut that works in any app.") }
        }
        .onDisappear(perform: stop)
    }
    private func record() {
        quick.pause()
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { e in
            if e.keyCode == UInt16(kVK_Escape) {
                stop()
                return nil
            }
            guard let s = Shortcut(e) else {
                NSSound.beep()
                return nil
            }
            stop()
            quick.set(s)
            return nil
        }
    }
    private func stop() {
        guard let m = monitor else { return }
        NSEvent.removeMonitor(m)
        monitor = nil
        quick.resume()
    }
}
