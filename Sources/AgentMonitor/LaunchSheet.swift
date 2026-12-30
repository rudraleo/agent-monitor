import AgentMonitorCore
import SwiftUI

/// Picks an agent and a folder, then hands over to the terminal.
struct LaunchSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openWindow) private var openWindow
    @Environment(LiveRuns.self) private var runs
    @State private var client = AgentClient.claudeCode
    @State private var chosenModel = ""
    @State private var effort = ""
    @State private var mode = ""
    @State private var folder = ""
    @State private var prompt = ""
    @State private var error: String?

    private var recent: [String] {
        var seen = Set<String>()
        return Array(
            model.sessions.filter { $0.machine.isEmpty }.map(\.cwd).filter {
                !$0.isEmpty && seen.insert($0).inserted && FileManager.default.fileExists(atPath: $0)
            }.prefix(12))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Start an agent").font(.title3.weight(.semibold))
            Form {
                let installed = AgentLaunch.clients.filter { AgentLaunch.isInstalled($0) }
                if installed.isEmpty {
                    LabeledContent("Agent") { Text("None of the agents this can start was found.").foregroundStyle(.secondary) }
                } else {
                    Picker("Agent", selection: $client) { ForEach(installed) { Text($0.name).tag($0) } }
                }
                TextField("Model", text: $chosenModel, prompt: Text(modelHint))
                Picker("Effort", selection: $effort) {
                    Text("Default").tag("")
                    ForEach(AgentLaunch.efforts(client), id: \.self) { Text($0 == "xhigh" ? "Extra high" : $0.capitalized).tag($0) }
                }
                Picker("Permissions", selection: $mode) {
                    Text("Default").tag("")
                    ForEach(AgentLaunch.modes(client), id: \.value) { Text($0.label).tag($0.value) }
                }
                LabeledContent("Folder") {
                    HStack {
                        Menu(folder.isEmpty ? "Choose a folder" : (folder as NSString).abbreviatingWithTildeInPath) {
                            ForEach(recent, id: \.self) { f in Button((f as NSString).abbreviatingWithTildeInPath) { folder = f } }
                            Divider()
                            Button("Other…", action: choose)
                        }
                    }
                }
                TextField("First message", text: $prompt, prompt: Text("Optional"), axis: .vertical).lineLimit(3...8)
            }
            Text(
                client == .claudeCode
                    ? "In the terminal it asks for permission as it normally does. Here, this app asks you, and Claude Code won't check whether you trust the folder."
                    : "It opens in your terminal and asks for permission there, as it normally does."
            ).fixedSize(horizontal: false, vertical: true).font(.callout).foregroundStyle(.secondary)
            if let error { Text(error).font(.callout).foregroundStyle(Palette.critical).fixedSize(horizontal: false, vertical: true) }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                if client == .claudeCode, AgentLaunch.isInstalled(client) {
                    Button("Run Here") {
                        do {
                            openWindow(id: "run", value: try runs.start(launch).id)
                            dismiss()
                        } catch { self.error = error.localizedDescription }
                    }.disabled(folder.isEmpty)
                }
                let found = AgentLaunch.isInstalled(client)
                Button("Start in Terminal") {
                    error = Launcher.open(launch)
                    if error == nil { dismiss() }
                }
                .keyboardShortcut(.defaultAction).disabled(folder.isEmpty || !found)
            }
        }
        .padding(24).frame(width: 520)
        .onChange(of: client) { (chosenModel, effort, mode) = ("", "", "") }
        .onAppear {
            if folder.isEmpty { folder = recent.first ?? "" }
            if !AgentLaunch.isInstalled(client) { client = AgentLaunch.clients.first { AgentLaunch.isInstalled($0) } ?? client }
        }
    }

    private var modelHint: String {
        switch client {
        case .claudeCode: "Default, or opus, sonnet, haiku"
        case .grokCLI: "Default, or a name from grok models"
        case .antigravity: "Default, or a name from agy models"
        default: "Default"
        }
    }
    private var launch: AgentLaunch {
        var l = AgentLaunch(client: client, folder: folder, prompt: prompt)
        (l.model, l.effort, l.mode) = (chosenModel.trimmingCharacters(in: .whitespaces), effort, mode)
        return l
    }

    private func choose() {
        let p = NSOpenPanel()
        p.canChooseDirectories = true
        p.canChooseFiles = false
        p.canCreateDirectories = true
        p.prompt = "Choose"
        if p.runModal() == .OK, let u = p.url { folder = u.path }
    }
}

@MainActor enum Launcher {
    /// Returns what went wrong, if anything.
    static func open(_ l: AgentLaunch) -> String? {
        do {
            let dir = Store.defaultURL.deletingLastPathComponent().appendingPathComponent("launch")
            let script = try l.script(tools: AgentTools(), in: dir)
            guard NSWorkspace.shared.open(script) else {
                try? FileManager.default.removeItem(at: script)
                return "macOS could not open your terminal."
            }
            return nil
        } catch { return error.localizedDescription }
    }
}

/// Carries on with a session that has ended.
struct ResumeButton: View {
    let session: SessionRow
    @Environment(LiveRuns.self) private var runs
    @Environment(\.openWindow) private var openWindow
    @State private var error: String?
    var body: some View {
        if AgentLaunch.clients.contains(session.client), session.status == .ended, !session.cwd.isEmpty, session.machine.isEmpty {
            if session.client == .claudeCode {
                Button("Resume Here", systemImage: "bubble.left") {
                    do {
                        openWindow(
                            id: "run",
                            value: try runs.start(AgentLaunch(client: .claudeCode, folder: session.cwd, resume: session.nativeID)).id)
                    } catch { self.error = error.localizedDescription }
                }.controlSize(.small)
            }
            Button("Resume in Terminal", systemImage: "play") {
                error = Launcher.open(AgentLaunch(client: session.client, folder: session.cwd, resume: session.nativeID))
            }
            .controlSize(.small)
            .alert("This session could not be resumed", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            } message: {
                Text(error ?? "")
            }
        }
    }
}
