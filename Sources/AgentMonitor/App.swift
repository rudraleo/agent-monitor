import AgentMonitorCore
import SwiftUI

@main
struct AgentMonitorApp: App {
    @State private var model = AppModel()
    @State private var nav = Navigation()
    @State private var extensions = ExtensionsModel()
    @State private var runs = LiveRuns()
    @State private var quick = QuickPanel()

    var body: some Scene {
        Window("Agent Monitor", id: "main") {
            RootView().modifier(ForceStop())
                .environment(model)
                .environment(nav)
                .environment(extensions)
                .environment(runs)
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
                    runs.stopAll()
                    model.endGlance()
                }
                .onAppear { Appearance.applySaved() }
                .task {
                    model.alerts.onOpen = { id in
                        if id.isEmpty { nav.page = .alerts } else { nav.open(session: id) }
                        nav.showMain()
                    }
                    model.alerts.onGo = { id in
                        guard let s = model.sessions.first(where: { $0.id == id }) else {
                            model.alerts.onOpen?(id)
                            return
                        }
                        Task { await Jump.go(to: s, nav: nav) }
                    }
                    await model.run()
                }
                .task { await Snapshot.runIfAsked(nav: nav, model: model, extensions: extensions) }
        }
        .defaultWindowPlacement { _, context in
            // Tall enough for the whole dashboard, but never larger than the screen.
            let screen = context.defaultDisplay.visibleRect.size
            return WindowPlacement(size: CGSize(width: min(1800, screen.width), height: min(1400, screen.height)))
        }
        .windowToolbarStyle(.unified)
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button("About Agent Monitor", action: AboutWindow.show)
            }
            CommandGroup(replacing: .newItem) {
                Button("Start an Agent…") { nav.launchShown = true }.keyboardShortcut("n")
            }
            CommandGroup(after: .toolbar) {
                Button("Talk to Leo") {
                    UserDefaults.standard.set(true, forKey: "companion")
                    nav.companionOpen.toggle()
                }.keyboardShortcut("b")
            }
        }

        WindowGroup("Claude Code", id: "run", for: UUID.self) { $id in RunWindow(id: id).environment(runs) }
            .defaultSize(width: 860, height: 720).restorationBehavior(.disabled)

        Settings { SettingsView().environment(model).environment(quick) }

        MenuBarExtra {
            MenuPanel().environment(model).environment(nav)
        } label: {
            MenuLabel(model: model, nav: nav, quick: quick)
        }
        .menuBarExtraStyle(.window)
    }
}

/// A view of its own, so a new count doesn't rebuild every window.
private struct MenuLabel: View {
    let model: AppModel, nav: Navigation, quick: QuickPanel
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        // The menu bar item is there as long as the app is, so it sets up what must work without a window.
        content.onAppear {
            nav.showMain = {
                openWindow(id: "main")
                NSApp.activate(ignoringOtherApps: true)
            }
            quick.start { AnyView(QuickPanelView { quick.close() }.environment(model).environment(nav)) }
        }
    }
    @ViewBuilder private var content: some View {
        // Sessions waiting for an answer replace the working count.
        if model.asking > 0 {
            Image(systemName: "exclamationmark.bubble.fill")
        } else {
            Image(nsImage: model.working > 0 ? BrandMark.menuBarWorking : BrandMark.menuBarIdle)
        }
        Text("\(model.asking > 0 ? model.asking : model.working)")
    }
}

extension Page {
    var symbol: String {
        switch self {
        case .dashboard: "gauge.with.dots.needle.50percent"
        case .sessions: "bubble.left.and.bubble.right"
        case .activity: "list.bullet"
        case .tools: "wrench.and.screwdriver"
        case .usage: "chart.bar"
        case .processes: "cpu"
        case .alerts: "bell"
        case .extensions: "puzzlepiece.extension"
        }
    }
}

enum Page: String, CaseIterable, Identifiable {
    case dashboard = "Dashboard"
    case sessions = "Sessions"
    case activity = "Activity"
    case tools = "Tools"
    case usage = "Usage"
    case processes = "Processes"
    case alerts = "Alerts"
    case extensions = "Extensions"
    var id: String { rawValue }
}

@MainActor @Observable final class Navigation {
    /// Opens the main window, or brings it forward.
    @ObservationIgnored var showMain: () -> Void = { NSApp.activate(ignoringOtherApps: true) }
    var page: Page = .dashboard
    var session: String?
    var tool: String?
    var askShown = false
    /// A question to ask as soon as the Ask window opens.
    var askFirst: String?
    var paletteShown = false
    var launchShown = false
    var companionOpen = false
    /// Whether the Sessions page shows columns by status instead of the list.
    var showsBoard = false
    /// A subagent chosen in the list, and the session it belongs to.
    struct Subagent: Equatable { var session: String, id: String }
    var subagent: Subagent?
    /// Sessions whose subagents are listed below them.
    var listsSubagents: Set<String> = []

    func ask(_ question: String? = nil) {
        askFirst = question
        askShown = true
    }

    func open(session id: String) {
        session = id
        subagent = nil
        showsBoard = false
        page = .sessions
    }
}

/// Says that figures may be missing, on every page, as any of them can show those figures.
private struct FormatNoticeView: View {
    var notice: FormatNotice
    @Environment(AppModel.self) private var model
    @Environment(\.openURL) private var openURL
    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Palette.warning)
            VStack(alignment: .leading, spacing: 2) {
                Text(notice.title).font(.callout.weight(.medium))
                Text(notice.message + " An update of Agent Monitor may fix this.").font(.caption).foregroundStyle(.secondary).fixedSize(
                    horizontal: false, vertical: true)
            }
            Spacer()
            Button("Hide") { model.hide(notice) }.buttonStyle(.borderless)
            Button("Report…") { openURL(notice.report(appVersion: BuildInfo.current.label)) }
                .help("Opens a new issue on GitHub with the agent, the versions and what is missing. Nothing is sent until you submit it.")
            Button("See Updates") { openURL(URL(string: "https://github.com/rudraleo/agent-monitor/releases")!) }
        }
        .controlSize(.small)
        .padding(10).background(RoundedRectangle(cornerRadius: 8).fill(.quaternary.opacity(0.4)))
        .padding(.horizontal, 20).padding(.top, 10)
    }
}

struct RootView: View {
    @AppStorage("companion") private var companion = true
    @State private var gaze = Gaze()
    @Environment(AppModel.self) private var model
    @Environment(Navigation.self) private var nav

    var body: some View {
        @Bindable var nav = nav
        VStack(spacing: 0) {
            if let e = model.error ?? model.alertError {
                Label {
                    Text(e)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Palette.warning)
                }
                .font(.callout).padding(8)
            }
            if let r = model.newRelease { ReleaseNoticeView(release: r) }
            ForEach(model.formatNotices) { FormatNoticeView(notice: $0) }
            switch nav.page {
            case .dashboard: DashboardView()
            case .sessions: SessionsView()
            case .activity: ActivityView()
            case .tools: ToolsView()
            case .usage: UsageView()
            case .processes: ProcessesView()
            case .alerts: AlertsView()
            case .extensions: ExtensionsView()
            }
        }
        .frame(minWidth: 1020, maxWidth: .infinity, minHeight: 560, maxHeight: .infinity)
        .toolbar {
            ToolbarItem(placement: .principal) {
                Picker("Page", selection: $nav.page) {
                    ForEach(Page.allCases) { p in
                        Text(p == .alerts && model.unseenAlerts > 0 ? "Alerts (\(model.unseenAlerts))" : p.rawValue).tag(p)
                    }
                }
                .pickerStyle(.segmented).labelsHidden()
            }
            if model.progress.bytesLeft > 5_000_000 {
                ToolbarItem(placement: .primaryAction) {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text("Reading history, \(Format.bytes(UInt64(model.progress.bytesLeft))) left").font(.caption)
                    }
                    .padding(.horizontal, 8)
                }
            }
            ToolbarItem(placement: .primaryAction) {
                Button {
                    nav.paletteShown.toggle()
                } label: {
                    Label("Go to", systemImage: "magnifyingglass")
                }
                .help("Go to any page or session (⌘K)")
                .keyboardShortcut("k")
            }
            ToolbarItem(placement: .primaryAction) {
                Button {
                    nav.ask()
                } label: {
                    Label("Ask", systemImage: "sparkles")
                }
                .help("Ask about your agents, answered on this Mac (⌘J)")
                .keyboardShortcut("j")
            }
        }
        .overlay { if companion { Companion(gaze: gaze) } }
        .onContinuousHover(coordinateSpace: .global) { if companion, case .active(let p) = $0 { gaze.point = p } }
        .overlay { if nav.paletteShown { CommandPalette() } }
        .sheet(isPresented: $nav.launchShown) { LaunchSheet() }
        .sheet(isPresented: $nav.askShown) { AskView() }
    }
}

/// The usual window, with which code this copy was made from below the version.
@MainActor enum AboutWindow {
    static func show() {
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        let details = NSAttributedString(
            string: BuildInfo.current.details.joined(separator: "\n"),
            attributes: [
                .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize), .foregroundColor: NSColor.secondaryLabelColor,
                .paragraphStyle: style,
            ])
        NSApp.orderFrontStandardAboutPanel(options: [.credits: details])
        NSApp.activate()
    }
}
